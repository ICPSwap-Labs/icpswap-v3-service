import Nat "mo:base/Nat";
import Int "mo:base/Int";
import Array "mo:base/Array";
import Iter "mo:base/Iter";
import List "mo:base/List";
import Buffer "mo:base/Buffer";
import Cycles "mo:base/ExperimentalCycles";
import Text "mo:base/Text";
import Result "mo:base/Result";
import Principal "mo:base/Principal";
import Option "mo:base/Option";
import Error "mo:base/Error";
import Time "mo:base/Time";
import Timer "mo:base/Timer";
import RBTree "mo:base/RBTree";
import HashMap "mo:base/HashMap";
import Bool "mo:base/Bool";
import Prim "mo:⛔";

import SafeUint "mo:commons/math/SafeUint";
import SafeInt "mo:commons/math/SafeInt";
import IntUtils "mo:commons/math/SafeInt/IntUtils";
import TextUtils "mo:commons/utils/TextUtils";
import ListUtils "mo:commons/utils/ListUtils";
import PrincipalUtils "mo:commons/utils/PrincipalUtils";
import CollectionUtils "mo:commons/utils/CollectionUtils";

import TokenFactory "mo:token-adapter/TokenFactory";
import TokenAdapterTypes "mo:token-adapter/Types";

import LiquidityMath "./libraries/LiquidityMath";
import LiquidityAmounts "./libraries/LiquidityAmounts";
import TickMath "./libraries/TickMath";
import SqrtPriceMath "./libraries/SqrtPriceMath";
import Tick "./libraries/Tick";
import BlockTimestamp "./libraries/BlockTimestamp";
import TickBitmap "./libraries/TickBitmap";
import BitMath "./libraries/BitMath";
import FullMath "./libraries/FullMath";
import SwapMath "./libraries/SwapMath";
import FixedPoint128 "./libraries/FixedPoint128";

import PoolUtils "./utils/PoolUtils";
import AccountUtils "./utils/AccountUtils";

import PositionTick "./components/PositionTick";
import TokenHolder "./components/TokenHolder";
import TokenAmount "./components/TokenAmount";
import SwapRecord "./components/SwapRecord";
import ICRC21 "./components/ICRC21";
import Job "./components/Job";
import Tx "./components/transaction";

import Types "./Types";
import ICRCTypes "./ICRCTypes";


shared (initMsg) actor class SwapPool(
    token0 : Types.Token,
    token1 : Types.Token,
    feeReceiverCid : Principal,
    trustedCanisterManagerCid : Principal,
    positionIndexCid : Principal
) = this {

    // --------------------------- Debug Log Buffer ------------------------------------
    private let _MAX_DEBUG_LOGS : Nat = 1000;
    private stable var _debugLogArray : [Text] = [];
    private var _debugLog : Buffer.Buffer<Text> = Buffer.Buffer<Text>(0);
    private var _debugLogWriteIndex : Nat = 0;
    private func _log(msg : Text) {
        let entry = Nat.toText(BlockTimestamp.blockTimestamp()) # " " # msg;
        if (_debugLog.size() < _MAX_DEBUG_LOGS) {
            _debugLog.add(entry);
        } else {
            _debugLog.put(_debugLogWriteIndex % _MAX_DEBUG_LOGS, entry);
        };
        _debugLogWriteIndex += 1;
    };
    public query ({ caller }) func getDebugLog(count : ?Nat) : async [Text] {
        _checkAdminPermission(caller);
        let size = _debugLog.size();
        if (size == 0) { return []; };
        let n = switch (count) { case (null) { size }; case (?c) { if (c > size) { size } else { c }; }; };
        if (size < _MAX_DEBUG_LOGS) {
            let start = if (size > n) { size - n } else { 0 };
            Array.tabulate(size - start, func(i : Nat) : Text = _debugLog.get(start + i));
        } else {
            Array.tabulate(n, func(i : Nat) : Text {
                _debugLog.get((_debugLogWriteIndex + _MAX_DEBUG_LOGS - n + i) % _MAX_DEBUG_LOGS);
            });
        };
    };

    private stable var _inited : Bool = false;
    public shared ({ caller }) func init (
        fee : Nat,
        tickSpacing : Int,
        sqrtPriceX96 : Nat,
    ) : async () {
        assert(not _inited);
        assert(_isAvailable(caller));
        _checkControllerPermission(caller);
        assert(fee < SwapMath.Nat1e6);

        _tick := switch (TickMath.getTickAtSqrtRatio(SafeUint.Uint160(sqrtPriceX96))) {
            case (#ok(r)) { r }; 
            case (#err(code)) { throw Error.reject("Pool initialization failed: " # code); }; 
        };
        _fee := fee;
        _tickSpacing := tickSpacing;
        _sqrtPriceX96 := sqrtPriceX96;
        _maxLiquidityPerTick := Tick.tickSpacingToMaxLiquidityPerTick(SafeInt.Int24(tickSpacing));
        _inited := true;
        _canisterId := ?Principal.fromActor(this);
        await _syncTokenFeeJob();
    };

    private stable var _canisterId : ?Principal = null;

    private stable var _admins : [Principal] = [
        // admin principal
        Principal.fromText("zka7g-2bsmx-4redq-x27yl-cfyzq-sfmif-rkhaj-tpen5-z33x2-eiv4b-aqe"),
        // info sync principal
        Principal.fromText("3c2zg-cvcgp-luz2w-ju52z-yvpuw-rxzdb-ibih4-ppsli-6qj7a-wg5ch-oae"),
    ];
    private stable var _available : Bool = true;
    // Independent of _available: upgrade flows toggle _available but never touch the mode.
    private stable var _mode : Types.PoolMode = #WithdrawOnly;
    private stable var _whiteList : [Principal] = [];
    // Overrides _whiteList. Controllers and admins are never treated as blacklisted.
    private stable var _blacklist : [Principal] = [];
    /// pool invariant metadatas.
    private stable var _token0 : Types.Token = PoolUtils.sort(token0, token1).0;
    private stable var _token1 : Types.Token = PoolUtils.sort(token0, token1).1;
    private stable var _fee : Nat = 0;
    private stable var _tickSpacing : Int = 0;
    private stable var _maxLiquidityPerTick : Nat = 0;

    private stable var _token0Fee : Nat = 0;
    private stable var _token1Fee : Nat = 0;
    private stable var _token0Principal : ?Principal = null;
    private stable var _token1Principal : ?Principal = null;

    private stable var _positionLimit : Nat = 10000;

    private stable var _recordState : SwapRecord.State = { records = []; retryCount = 0; errors = []; };
    private stable var _tokenHolderState : TokenHolder.State = { token0 = _token0; token1 = _token1; balances = []; };
    private stable var _tokenAmountState : TokenAmount.State = {
        tokenAmount0 = 0;
        tokenAmount1 = 0;
        swapFee0Repurchase = 0;
        swapFee1Repurchase = 0;
        withdrawErrorLogIndex = 0;
        withdrawErrorLog = [];
    };

    /// pool invariant metadatas.
    private stable var _tick : Int = 0;
    private stable var _sqrtPriceX96 : Nat = 0;
    private stable var _liquidity : Nat = 0;
    private stable var _feeGrowthGlobal0X128 : Nat = 0;
    private stable var _feeGrowthGlobal1X128 : Nat = 0;
    private stable var _nextPositionId : Nat = 1;

    private stable var _userPositionsEntries : [(Nat, Types.UserPositionInfo)] = [];
    private stable var _positionsEntries : [(Text, Types.PositionInfo)] = [];
    private stable var _tickBitmapsEntries : [(Int, Nat)] = [];
    private stable var _ticksEntries : [(Text, Types.TickInfo)] = [];
    private stable var _userPositionIdsEntries : [(Text, [Nat])] = [];
    private stable var _allowancedUserPositionEntries : [(Nat, Text)] = [];

    private var _positionTickService : PositionTick.Service = PositionTick.Service(_userPositionsEntries, _positionsEntries, _tickBitmapsEntries, _ticksEntries, _userPositionIdsEntries, _allowancedUserPositionEntries);
    private var _tokenHolderService : TokenHolder.Service = TokenHolder.Service(_tokenHolderState);
    private var _swapRecordService : SwapRecord.Service = SwapRecord.Service(_recordState);
    private var _tokenAmountService : TokenAmount.Service = TokenAmount.Service(_tokenAmountState);

    private stable var _txsEntries : [(Nat, Tx.Transaction)] = [];
    private stable var _txIndex : Nat = 0;
    private var _txState : Tx.State = Tx.State(_txIndex, _txsEntries);

    private var _token0Act : TokenAdapterTypes.TokenAdapter = TokenFactory.getAdapter(_token0.address, _token0.standard);
    private var _token1Act : TokenAdapterTypes.TokenAdapter = TokenFactory.getAdapter(_token1.address, _token1.standard);
    private let _trustAct = actor (Principal.toText(trustedCanisterManagerCid)) : actor { isCanisterTrusted : shared query (Principal) -> async Bool; };
    private let _positionIndexAct = actor (Principal.toText(positionIndexCid)) : Types.PositionIndexActor;
    
    // --------------------------- limit order ------------------------------------
    private stable var _isLimitOrderAvailable = true;
    public shared (msg) func setLimitOrderAvailable(available : Bool) : async () {
        _assertAccessible(msg.caller);
        _checkAdminPermission(msg.caller);
        // If turning off limit orders and they were previously enabled
        if (not available and _isLimitOrderAvailable) {
            // Clear the limit order stack
            _limitOrderStack := List.nil<(Types.LimitOrderType, Types.LimitOrderKey, Types.LimitOrderValue)>();
            // Clear both RB trees
            _lowerLimitOrders := RBTree.RBTree<Types.LimitOrderKey, Types.LimitOrderValue>(_limitOrderKeyCompare);
            _upperLimitOrders := RBTree.RBTree<Types.LimitOrderKey, Types.LimitOrderValue>(_limitOrderKeyCompare);
            // Clear pending execution state
            _pendingExecution := null;
            _pendingRetryCount := 0;
            _pendingGeneration += 1;
        };
        _isLimitOrderAvailable := available;
    };
    public query func getLimitOrderAvailabilityState() : async Result.Result<Bool, Types.Error> { #ok(_isLimitOrderAvailable); };

    private stable var _limitOrderStack : List.List<(Types.LimitOrderType, Types.LimitOrderKey, Types.LimitOrderValue)> = List.nil<(Types.LimitOrderType, Types.LimitOrderKey, Types.LimitOrderValue)>();
    private func _pushLimitOrderStack(limitOrder : (Types.LimitOrderType, Types.LimitOrderKey, Types.LimitOrderValue)) : () { _limitOrderStack := ?(limitOrder, _limitOrderStack); };
    private func _popLimitOrderStack() : ?(Types.LimitOrderType, Types.LimitOrderKey, Types.LimitOrderValue) { switch _limitOrderStack { case null { null }; case (?(h, t)) { _limitOrderStack := t; ?h }; }; };
    public query func getLimitOrderStack() : async Result.Result<[(Types.LimitOrderType, Types.LimitOrderKey, Types.LimitOrderValue)], Types.Error> { return #ok(List.toArray(_limitOrderStack)); };

    private stable var _pendingExecution : ?(Types.LimitOrderType, Types.LimitOrderKey, Types.LimitOrderValue) = null;
    private stable var _pendingRetryCount : Nat = 0;
    private var _pendingGeneration : Nat = 0;
    private let _MAX_LIMIT_ORDER_RETRIES : Nat = 3;
    private stable var _failedLimitOrders : [(Types.LimitOrderType, Types.LimitOrderKey, Types.LimitOrderValue)] = [];
    private var _failedLimitOrderBuffer : Buffer.Buffer<(Types.LimitOrderType, Types.LimitOrderKey, Types.LimitOrderValue)> = Buffer.Buffer<(Types.LimitOrderType, Types.LimitOrderKey, Types.LimitOrderValue)>(0);
    public query func getFailedLimitOrders() : async Result.Result<[(Types.LimitOrderType, Types.LimitOrderKey, Types.LimitOrderValue)], Types.Error> {
        return #ok(Buffer.toArray(_failedLimitOrderBuffer));
    };

    private func _limitOrderKeyCompare(x : Types.LimitOrderKey, y : Types.LimitOrderKey) : { #less; #equal; #greater } {
        if (x.tickLimit < y.tickLimit) { #less } 
        else if (x.tickLimit == y.tickLimit) {
            if (x.timestamp < y.timestamp) { #less } else if (x.timestamp == y.timestamp) { #equal } else { #greater };
        } 
        else { #greater }
    };
    private stable var _lowerLimitOrderEntries : [(Types.LimitOrderKey, Types.LimitOrderValue)] = [];
    private stable var _upperLimitOrderEntries : [(Types.LimitOrderKey, Types.LimitOrderValue)] = [];
    private var _lowerLimitOrders = RBTree.RBTree<Types.LimitOrderKey, Types.LimitOrderValue>(_limitOrderKeyCompare);
    private var _upperLimitOrders = RBTree.RBTree<Types.LimitOrderKey, Types.LimitOrderValue>(_limitOrderKeyCompare);
    private func _checkLimitOrder() : async () {
        if (not _isLimitOrderAvailable) { return; };
        var count : Nat = 0;
        // A limit order is fully filled (input fully converted to output) only when the
        // current tick is outside the position's range. Trigger off position bounds, not
        // tickLimit. RBTree ordering by tickLimit does not match position-bound ordering,
        // so we cannot break early.
        // Orders of blacklisted owners stay in the tree and trigger once the owner is removed from the blacklist.
        for ((key, value) in RBTree.iter(_lowerLimitOrders.share(), #bwd)) {
            let pos = _positionTickService.getUserPosition(value.userPositionId);
            if (_tick < pos.tickLower and not _isBlacklisted(value.owner)) {
                _log("[INFO][_checkLimitOrder] match Lower: pid=" # Nat.toText(value.userPositionId) # " tick=" # Int.toText(_tick) # " tickLower=" # Int.toText(pos.tickLower) # " tickUpper=" # Int.toText(pos.tickUpper) # " tickLimit=" # Int.toText(key.tickLimit));
                _lowerLimitOrders.delete({ timestamp = key.timestamp; tickLimit = key.tickLimit; });
                _pushLimitOrderStack((#Lower, key, value));
                count += 1;
            };
        };
        for ((key, value) in RBTree.iter(_upperLimitOrders.share(), #fwd)) {
            let pos = _positionTickService.getUserPosition(value.userPositionId);
            if (_tick >= pos.tickUpper and not _isBlacklisted(value.owner)) {
                _log("[INFO][_checkLimitOrder] match Upper: pid=" # Nat.toText(value.userPositionId) # " tick=" # Int.toText(_tick) # " tickLower=" # Int.toText(pos.tickLower) # " tickUpper=" # Int.toText(pos.tickUpper) # " tickLimit=" # Int.toText(key.tickLimit));
                _upperLimitOrders.delete({ timestamp = key.timestamp; tickLimit = key.tickLimit; });
                _pushLimitOrderStack((#Upper, key, value));
                count += 1;
            };
        };
        if (count > 0) {
            ignore Timer.setTimer<system>(#nanoseconds(0), _autoDecrease);
        };
    };

    // Watchdog delay with exponential backoff + jitter to avoid timer-storm alignment under
    // contention. Retry 0 → ~10s, retry 1 → ~20s, retry 2 → ~40s; jitter is ±~12.5% derived
    // from Time.now() (deterministic per scheduling moment, but spreads across retries).
    private func _watchdogDelaySeconds(retryCount : Nat) : Nat {
        let base : Nat = 10 * (2 ** retryCount);          // 10, 20, 40 ...
        let jitterRange : Nat = base / 4;                 // 25% spread
        let jitter : Nat = if (jitterRange == 0) { 0 } else { Int.abs(Time.now()) % jitterRange };
        let half : Nat = jitterRange / 2;
        if (jitter >= half) { base + (jitter - half) } else { base - (half - jitter) };
    };

    // Message 1: pop from stack, set _pendingExecution, schedule execution in separate message.
    // If _pendingExecution is already set, a previous _executeAutoDecrease must have trapped — handle retry.
    private func _autoDecrease() : async () {
        switch (_pendingExecution) {
            case (?pending) {
                _pendingRetryCount += 1;
                if (_pendingRetryCount >= _MAX_LIMIT_ORDER_RETRIES) {
                    _failedLimitOrderBuffer.add(pending);
                    _log("[WARN][_autoDecrease] Limit order skipped after " # Nat.toText(_MAX_LIMIT_ORDER_RETRIES) # " retries: " # debug_show(pending));
                    _pendingExecution := null;
                    _pendingRetryCount := 0;
                    _pendingGeneration += 1;
                    // Fall through to process remaining stack items
                } else {
                    _log("[INFO][_autoDecrease] retry attempt=" # Nat.toText(_pendingRetryCount) # " pending=" # debug_show(pending));
                    ignore Timer.setTimer<system>(#nanoseconds(0), _executeAutoDecrease);
                    let gen = _pendingGeneration;
                    let delay = _watchdogDelaySeconds(_pendingRetryCount);
                    ignore Timer.setTimer<system>(#seconds(delay), func() : async () {
                        if (gen == _pendingGeneration) { await _autoDecrease(); };
                    });
                    return;
                };
            };
            case null {};
        };
        label scan loop {
            switch (_popLimitOrderStack()) {
                case (?(limitOrderType, key, value)) {
                    // If tick bounced back into the position's range, the order is no longer
                    // fully filled — restore it to the RBTree and try next.
                    switch (limitOrderType) {
                        case (#Lower) {
                            let pos = _positionTickService.getUserPosition(value.userPositionId);
                            if (_tick >= pos.tickLower) {
                                _log("[INFO][_autoDecrease] bounce-back Lower: pid=" # Nat.toText(value.userPositionId) # " tick=" # Int.toText(_tick) # " tickLower=" # Int.toText(pos.tickLower));
                                _lowerLimitOrders.put(key, value); continue scan;
                            };
                        };
                        case (#Upper) {
                            let pos = _positionTickService.getUserPosition(value.userPositionId);
                            if (_tick < pos.tickUpper) {
                                _log("[INFO][_autoDecrease] bounce-back Upper: pid=" # Nat.toText(value.userPositionId) # " tick=" # Int.toText(_tick) # " tickUpper=" # Int.toText(pos.tickUpper));
                                _upperLimitOrders.put(key, value); continue scan;
                            };
                        };
                    };
                    _pendingExecution := ?(limitOrderType, key, value);
                    _pendingRetryCount := 0;
                    _pendingGeneration += 1;
                    ignore Timer.setTimer<system>(#nanoseconds(0), _executeAutoDecrease);
                    let gen = _pendingGeneration;
                    let delay = _watchdogDelaySeconds(0);
                    ignore Timer.setTimer<system>(#seconds(delay), func() : async () {
                        if (gen == _pendingGeneration) { await _autoDecrease(); };
                    });
                    return;
                };
                case null {};
            };
            break scan;
        };
    };

    // Message 2: execute the pending limit order. If _decreaseLiquidity traps,
    // _pendingExecution survives (committed in message 1) and _autoDecrease retries.
    private func _executeAutoDecrease() : async () {
        switch (_pendingExecution) {
            case (?(limitOrderType, key, value)) {
                var userPositionInfo = _positionTickService.getUserPosition(value.userPositionId);
                let typeText = switch (limitOrderType) { case (#Lower) "Lower"; case (#Upper) "Upper"; };
                _log("[INFO][_executeAutoDecrease] start: pid=" # Nat.toText(value.userPositionId) # " type=" # typeText # " tick=" # Int.toText(_tick) # " tickLower=" # Int.toText(userPositionInfo.tickLower) # " tickUpper=" # Int.toText(userPositionInfo.tickUpper) # " tickLimit=" # Int.toText(key.tickLimit) # " liquidity=" # Nat.toText(userPositionInfo.liquidity) # " expectedAmount0In=" # Nat.toText(value.token0InAmount) # " expectedAmount1In=" # Nat.toText(value.token1InAmount));
                let txIndex = _txState.startExecuteLimitOrder(value.owner, _getCanisterId(), value.userPositionId, _getToken0WithPrincipal(), _getToken1WithPrincipal(), value.token0InAmount, value.token1InAmount, key.tickLimit);
                let result = _decreaseLiquidity(
                    value.owner,
                    { removeLimitOrder = false; },
                    { positionId = value.userPositionId; liquidity = Nat.toText(userPositionInfo.liquidity); }
                );
                switch (result) {
                    case (#ok(res)) {
                        _log("[INFO][_executeAutoDecrease] done: pid=" # Nat.toText(value.userPositionId) # " amount0=" # Nat.toText(res.amount0) # " amount1=" # Nat.toText(res.amount1));
                        switch (_txState.getTransaction(txIndex)) {
                            case (null) { _log("[WARN][_executeAutoDecrease] Transaction not found: txIndex=" # Nat.toText(txIndex)); };
                            case (?_tx) {
                                try { _pushSwapInfoCache(_txState.executeLimitOrderCompleted(txIndex, res.amount0, res.amount1)); } catch (e) { _log("[WARN][_executeAutoDecrease] Push swap info cache failed (executeLimitOrder): txIndex=" # Nat.toText(txIndex) # ", error=" # Error.message(e)); };
                                try { _pushSwapInfoCache(_txState.createCompletedDecreaseLiquidity(value.owner, _getCanisterId(), value.userPositionId, _getToken0WithPrincipal(), _getToken1WithPrincipal(), userPositionInfo.liquidity, res.amount0, res.amount1)); } catch (e) { _log("[WARN][_executeAutoDecrease] Push swap info cache failed (decreaseLiquidity): txIndex=" # Nat.toText(txIndex) # ", error=" # Error.message(e)); };
                            };
                        };
                        let from = { owner = _getCanisterId(); subaccount = null; };
                        let to = { owner = value.owner; subaccount = null; };
                        if (res.amount0 > _token0Fee) {
                            let wTxIndex = _txState.startWithdraw(value.owner, _getCanisterId(), _getToken0Principal(), from, to, res.amount0, _token0Fee, _token0.standard);
                            _enqueueWithdraw<system>(wTxIndex, _token0, value.owner, from, to, res.amount0, _token0Fee, ?PoolUtils.natToBlob(wTxIndex));
                        };
                        if (res.amount1 > _token1Fee) {
                            let wTxIndex = _txState.startWithdraw(value.owner, _getCanisterId(), _getToken1Principal(), from, to, res.amount1, _token1Fee, _token1.standard);
                            _enqueueWithdraw<system>(wTxIndex, _token1, value.owner, from, to, res.amount1, _token1Fee, ?PoolUtils.natToBlob(wTxIndex));
                        };
                    };
                    case (#err(err)) {
                        _log("[ERROR][_executeAutoDecrease] failed: pid=" # Nat.toText(value.userPositionId) # " error=" # debug_show(err));
                        ignore _txState.executeLimitOrderFailed(txIndex, debug_show(err));
                        _failedLimitOrderBuffer.add((limitOrderType, key, value));
                    };
                };
                _pendingExecution := null;
                _pendingRetryCount := 0;
                _pendingGeneration += 1;
                // Continue draining remaining stack items
                if (not List.isNil(_limitOrderStack)) {
                    ignore Timer.setTimer<system>(#nanoseconds(0), _autoDecrease);
                };
            };
            case null {};
        };
    };
    
    private stable var _withdrawQueue = List.nil<Types.WithdrawQueueItem>();
    // Queue items whose caller or recipient is blacklisted. The balance is already deducted,
    // so they go back into _withdrawQueue once neither principal is blacklisted.
    private stable var _heldWithdraws = List.nil<Types.WithdrawQueueItem>();
    private var _isProcessingWithdrawQueue : Bool = false;
    private var _withdrawQueueGeneration : Nat = 0;
    // Items popped from _withdrawQueue whose ledger call has not returned yet. A force restart does not clear this,
    // so a superseded processor's pending transfer stays visible to deleteFailedTransaction.
    private var _inFlightWithdraws = List.nil<Nat>();

    private func _isWithdrawInFlight(txIndex : Nat) : Bool {
        List.some<Nat>(_inFlightWithdraws, func(i : Nat) : Bool { i == txIndex });
    };

    private func _removeInFlightWithdraw(txIndex : Nat) : () {
        _inFlightWithdraws := List.filter<Nat>(_inFlightWithdraws, func(i : Nat) : Bool { i != txIndex });
    };
    
    private func _enqueueWithdraw<system>(txIndex: Nat, token: Types.Token, caller: Principal, from: Tx.Account, to: Tx.Account, amount: Nat, fee: Nat, memo: ?Blob) : () {
        _withdrawQueue := List.append(_withdrawQueue, List.make({
            txIndex = txIndex; token = token; caller = caller; from = from; to = to; amount = amount; fee = fee; memo = memo;
        }));
        _tryStartProcessing<system>();
    };
    
    private func _tryStartProcessing<system>() : () {
        if (not _isProcessingWithdrawQueue and not List.isNil(_withdrawQueue)) {
            _isProcessingWithdrawQueue := true;
            ignore Timer.setTimer<system>(#nanoseconds(0), _processWithdrawQueue);
        };
    };

    private func _isWithdrawBlocked(item : Types.WithdrawQueueItem) : Bool {
        _isBlacklisted(item.caller) or _isBlacklisted(item.to.owner)
    };

    private func _isHeldWithdraw(txIndex : Nat) : Bool {
        List.some<Types.WithdrawQueueItem>(_heldWithdraws, func(item : Types.WithdrawQueueItem) : Bool { item.txIndex == txIndex });
    };

    private func _releaseHeldWithdraws<system>() : () {
        let (blocked, released) = List.partition<Types.WithdrawQueueItem>(_heldWithdraws, _isWithdrawBlocked);
        _heldWithdraws := blocked;
        if (not List.isNil(released)) {
            _withdrawQueue := List.append(_withdrawQueue, released);
            _tryStartProcessing<system>();
        };
    };
    
    private func _processWithdrawQueue() : async () {
        let myGeneration = _withdrawQueueGeneration;
        switch (List.pop(_withdrawQueue)) {
            case (null, _) { _isProcessingWithdrawQueue := false; return; };
            case (?item, rest) {
                // Check if transaction still exists before processing
                switch (_txState.getTransaction(item.txIndex)) {
                    case (null) {
                        // Transaction already completed/deleted (e.g., by refund)
                        _withdrawQueue := rest;
                        if (not List.isNil(rest)) { ignore Timer.setTimer<system>(#nanoseconds(500_000_000), _processWithdrawQueue); } else { _isProcessingWithdrawQueue := false; };
                    };
                    case (?tx) {
                        // Transaction exists, check if it's still in a state that needs withdraw
                        var shouldProcess = switch (tx.action) {
                            case (#Withdraw(info)) { info.status == #Created or info.status == #CreditCompleted };
                            // Only process if withdraw hasn't been completed yet
                            case (#OneStepSwap(info)) { info.status == #SwapCompleted or info.status == #WithdrawCreditCompleted };
                            case (_) { false };
                        };

                        if (not shouldProcess) {
                            _withdrawQueue := rest;
                            if (not List.isNil(rest)) { ignore Timer.setTimer<system>(#nanoseconds(500_000_000), _processWithdrawQueue); } else { _isProcessingWithdrawQueue := false; };
                        } else if (_isWithdrawBlocked(item)) {
                            _withdrawQueue := rest;
                            _heldWithdraws := List.append(_heldWithdraws, List.make(item));
                            _log("[WARN][_processWithdrawQueue] Withdraw held for blacklisted principal: txIndex=" # Nat.toText(item.txIndex) # ", caller=" # Principal.toText(item.caller) # ", to=" # Principal.toText(item.to.owner));
                            if (not List.isNil(rest)) { ignore Timer.setTimer<system>(#nanoseconds(0), _processWithdrawQueue); } else { _isProcessingWithdrawQueue := false; };
                        } else {
                            // Normal processing
                            _withdrawQueue := rest;
                            let tokenAct = if (item.token.address == _token0.address) { _token0Act } else { _token1Act };

                            _inFlightWithdraws := List.push(item.txIndex, _inFlightWithdraws);
                            try {
                                ignore await _withdraw(item.txIndex, item.token, tokenAct, item.caller, item.from, item.to, item.amount, item.fee, item.memo);
                            } catch (e) {
                                // Log error but continue processing queue
                                _log("[ERROR][_processWithdrawQueue] Withdraw failed: txIndex=" # Nat.toText(item.txIndex) # ", error=" # Error.message(e));
                            } finally {
                                _removeInFlightWithdraw(item.txIndex);
                            };

                            // Superseded by force restart — stop this processor
                            if (myGeneration != _withdrawQueueGeneration) { return; };

                            if (not List.isNil(_withdrawQueue)) { ignore Timer.setTimer<system>(#nanoseconds(500_000_000), _processWithdrawQueue); }
                            else { _isProcessingWithdrawQueue := false; };
                        };
                    };
                };
            };
        };
    };
    
    private func _hasActiveLimitOrder(userPositionId: Nat) : Bool {
        // Check upper limit orders
        for ((_, value) in RBTree.iter(_upperLimitOrders.share(), #fwd)) {
            if (value.userPositionId == userPositionId) { return true; };
        };
        // Check lower limit orders
        for ((_, value) in RBTree.iter(_lowerLimitOrders.share(), #fwd)) {
            if (value.userPositionId == userPositionId) { return true; };
        };
        // Check pending execution
        switch (_pendingExecution) {
            case (?(_, _, value)) { if (value.userPositionId == userPositionId) { return true; }; };
            case null {};
        };
        // Check limit order stack
        var stack = _limitOrderStack;
        label scan loop {
            switch stack {
                case (?(( _, _, value), rest)) {
                    if (value.userPositionId == userPositionId) { return true; };
                    stack := rest;
                    continue scan;
                };
                case null {};
            };
            break scan;
        };
        return false;
    };
    private func _deleteLimitOrderByPositionId(userPositionId: Nat) : () {
        // Check and delete from upper limit orders
        var upperOrdersToKeep = RBTree.RBTree<Types.LimitOrderKey, Types.LimitOrderValue>(_limitOrderKeyCompare);
        for ((key, value) in RBTree.iter(_upperLimitOrders.share(), #fwd)) {
            if (value.userPositionId != userPositionId) {
                upperOrdersToKeep.put(key, value);
            };
        };
        _upperLimitOrders := upperOrdersToKeep;
        // Check and delete from lower limit orders
        var lowerOrdersToKeep = RBTree.RBTree<Types.LimitOrderKey, Types.LimitOrderValue>(_limitOrderKeyCompare);
        for ((key, value) in RBTree.iter(_lowerLimitOrders.share(), #fwd)) {
            if (value.userPositionId != userPositionId) {
                lowerOrdersToKeep.put(key, value);
            };
        };
        _lowerLimitOrders := lowerOrdersToKeep;
    };
    public query func getLimitOrders() : async Result.Result<{
        lowerLimitOrders : [(Types.LimitOrderKey, Types.LimitOrderValue)];
        upperLimitOrders : [(Types.LimitOrderKey, Types.LimitOrderValue)];
    }, Types.Error> {
        return #ok({
            lowerLimitOrders = Iter.toArray(RBTree.iter(_lowerLimitOrders.share(), #bwd));
            upperLimitOrders = Iter.toArray(RBTree.iter(_upperLimitOrders.share(), #fwd));
        });
    };
    public query func getUserLimitOrders(user : Principal) : async Result.Result<{ 
        lowerLimitOrderIds : [{ timestamp:Nat; userPositionId:Nat; }]; 
        upperLimitOrdersIds : [{ timestamp:Nat; userPositionId:Nat; }]; 
    }, Types.Error> {
        var lowerLimitOrderIds : Buffer.Buffer<{ timestamp:Nat; userPositionId:Nat; }> = Buffer.Buffer<{ timestamp:Nat; userPositionId:Nat; }>(0);
        var upperLimitOrderIds : Buffer.Buffer<{ timestamp:Nat; userPositionId:Nat; }> = Buffer.Buffer<{ timestamp:Nat; userPositionId:Nat; }>(0);
        for ((key, value) in RBTree.iter(_upperLimitOrders.share(), #fwd)) {
            if (Principal.equal(user, value.owner)) {
                upperLimitOrderIds.add({ timestamp=key.timestamp; userPositionId=value.userPositionId; });
            };
        };
        for ((key, value) in RBTree.iter(_lowerLimitOrders.share(), #bwd)) {
            if (Principal.equal(user, value.owner)) {
                lowerLimitOrderIds.add({ timestamp=key.timestamp; userPositionId=value.userPositionId; });
            };
        };
        return #ok({
            lowerLimitOrderIds = Buffer.toArray(lowerLimitOrderIds);
            upperLimitOrdersIds = Buffer.toArray(upperLimitOrderIds);
        });
    };
    
    public query func getWithdrawQueueInfo() : async Result.Result<{
        isProcessing: Bool;
        queueSize: Nat;
        items: [Types.WithdrawQueueItem];
    }, Types.Error> {
        return #ok({
            isProcessing = _isProcessingWithdrawQueue;
            queueSize = List.size(_withdrawQueue);
            items = List.toArray(_withdrawQueue);
        });
    };

    public query ({ caller }) func getUserWithdrawQueue() : async Result.Result<Types.UserWithdrawQueueInfo, Types.Error> {
        let itemsArray = List.toArray(List.filter<Types.WithdrawQueueItem>(_withdrawQueue, func(item) { Principal.equal(caller, item.caller); }));
        
        var token0TotalAmount: Nat = 0;
        var token1TotalAmount: Nat = 0;
        for (item in itemsArray.vals()) {
            if (Text.equal(item.token.address, _token0.address)) {
                token0TotalAmount := token0TotalAmount + item.amount;
            } else if (Text.equal(item.token.address, _token1.address)) {
                token1TotalAmount := token1TotalAmount + item.amount;
            };
        };
        
        return #ok({
            items = itemsArray;
            token0TotalAmount = token0TotalAmount;
            token1TotalAmount = token1TotalAmount;
        });
    };

    // Restart withdraw queue processing (with optional force flag)
    public shared ({ caller }) func restartWithdrawQueueProcessing(force: Bool) : async Result.Result<Text, Types.Error> {
        _assertAccessible(caller);
        _checkAdminPermission(caller);
        
        if (List.isNil(_withdrawQueue)) { return #ok("Queue is empty, no need to restart"); };
        if (not force and _isProcessingWithdrawQueue) { return #ok("Processing is already active. Use force=true to force restart"); };
        
        if (force) {
            _withdrawQueueGeneration += 1;
            _isProcessingWithdrawQueue := false;
        };
        _tryStartProcessing<system>();
        
        if (force) { return #ok("Processing force restarted"); }
        else { return #ok("Processing restarted"); };
    };
    
    public query func getSortedUserLimitOrders(user : Principal) : async Result.Result<[{ timestamp:Nat; userPositionId:Nat; token0InAmount:Nat; token1InAmount:Nat; tickLimit:Int; }], Types.Error> {
        var allLimitOrders : Buffer.Buffer<{ timestamp:Nat; userPositionId:Nat; token0InAmount:Nat; token1InAmount:Nat; tickLimit:Int; }> = Buffer.Buffer<{ timestamp:Nat; userPositionId:Nat; token0InAmount:Nat; token1InAmount:Nat; tickLimit:Int; }>(0);
        for ((key, value) in RBTree.iter(_upperLimitOrders.share(), #fwd)) {
            if (Principal.equal(user, value.owner)) {
                allLimitOrders.add({ 
                    timestamp=key.timestamp; 
                    userPositionId=value.userPositionId;
                    token0InAmount=value.token0InAmount;
                    token1InAmount=value.token1InAmount;
                    tickLimit=key.tickLimit;
                });
            };
        };
        for ((key, value) in RBTree.iter(_lowerLimitOrders.share(), #bwd)) {
            if (Principal.equal(user, value.owner)) {
                allLimitOrders.add({ 
                    timestamp=key.timestamp; 
                    userPositionId=value.userPositionId;
                    token0InAmount=value.token0InAmount;
                    token1InAmount=value.token1InAmount;
                    tickLimit=key.tickLimit;
                });
            };
        };
        let sortedOrders = Array.sort<{ timestamp:Nat; userPositionId:Nat; token0InAmount:Nat; token1InAmount:Nat; tickLimit:Int; }>(
            Buffer.toArray(allLimitOrders), func(a, b) { Nat.compare(b.timestamp, a.timestamp) }
        );
        return #ok(sortedOrders);
    };

    private func _assertAccessible(caller : Principal) { assert(_isAvailable(caller) and not _isBlacklisted(caller)); };

    private func _assertNotAnonymous(caller : Principal) { assert(not Principal.isAnonymous(caller)); };
    
    private func _checkAmount(amountDesired : Nat, operator : Principal, token : Types.Token) : Bool {
        var balance = _tokenHolderService.getBalance(operator, token);
        if (amountDesired > balance) { return false };
        return true;
    };
    
    private func _checkAmounts(amount0Desired : Nat, amount1Desired : Nat, operator : Principal) : Bool {
        var accountBalance : TokenHolder.AccountBalance = _tokenHolderService.getBalances(operator);
        if (amount0Desired > accountBalance.balance0 or amount1Desired > accountBalance.balance1) { return false; };
        return true;
    };

    private func _checkUserPositionLimit() : Bool {
        if (_positionTickService.getUserPositions().size() >= _positionLimit) { return false; };
        return true;
    };

    private func _hasUserPosition(owner: Principal) : Bool {
        let positionIds = _positionTickService.getUserPositionIdsByOwner(PrincipalUtils.toAddress(owner));
        return positionIds.size() > 0;
    };

    private func _getCanisterId() : Principal {
        switch (_canisterId) {
            case (?canisterId) { canisterId };
            case (null) { let cid = Principal.fromActor(this); _canisterId := ?cid; cid; };
        };
    };

    private func _getToken0Principal() : Principal {
        switch (_token0Principal) {
            case (?principal) { principal };
            case (null) { let _principal = Principal.fromText(_token0.address); _token0Principal := ?_principal; _principal; };
        };
    };

    private func _getToken1Principal() : Principal {
        switch (_token1Principal) {
            case (?principal) { principal };
            case (null) { let _principal = Principal.fromText(_token1.address); _token1Principal := ?_principal; _principal; };
        };
    };

    private func _getToken0WithPrincipal() : { address : Principal; standard : Text; } {
        { address = _getToken0Principal(); standard = _token0.standard };
    };

    private func _getToken1WithPrincipal() : { address : Principal; standard : Text; } {
        { address = _getToken1Principal(); standard = _token1.standard };
    };

    private func _addLiquidity(tickLower : Int, tickUpper : Int, amount0Desired : SafeUint.Uint256, amount1Desired : SafeUint.Uint256) : Result.Result<{ amount0 : Nat; amount1 : Nat; liquidityDelta : Nat }, Text> {
        var sqrtPriceX96 = SafeUint.Uint160(_sqrtPriceX96);
        var sqrtRatioAX96 = switch (TickMath.getSqrtRatioAtTick(SafeInt.Int24(tickLower))) {
            case (#ok(r)) { SafeUint.Uint160(r) };
            case (#err(code)) {
                return #err("compute sqrtRatioAX96 failed: " # debug_show (code));
            };
        };
        var sqrtRatioBX96 = switch (TickMath.getSqrtRatioAtTick(SafeInt.Int24(tickUpper))) {
            case (#ok(r)) { SafeUint.Uint160(r) };
            case (#err(code)) {
                return #err("compute sqrtRatioBX96 failed: " # debug_show (code));
            };
        };
        var liquidityDelta = LiquidityAmounts.getLiquidityForAmounts(
            sqrtPriceX96,
            sqrtRatioAX96,
            sqrtRatioBX96,
            amount0Desired,
            amount1Desired,
        );
        var data = switch (
            _positionTickService.modifyPosition(
                _tick,
                _sqrtPriceX96,
                _liquidity,
                _feeGrowthGlobal0X128,
                _feeGrowthGlobal1X128,
                _maxLiquidityPerTick,
                _tickSpacing,
                tickLower,
                tickUpper,
                liquidityDelta,
            )
        ) {
            case (#ok(result)) { result };
            case (#err(code)) {
                return #err("modify position failed: " # debug_show (code));
            };
        };
        if (data.amount0 < 0 or data.amount1 < 0) {
            return #err("add liquidity produced negative amounts: amount0=" # debug_show (data.amount0) # ", amount1=" # debug_show (data.amount1));
        };
        _liquidity := data.liquidityAfter;

        return #ok({
            amount0 = IntUtils.toNat(data.amount0, 256);
            amount1 = IntUtils.toNat(data.amount1, 256);
            liquidityDelta = liquidityDelta;
        });
    };

    // Tracking-only subtraction for _tokenAmountService: clamp to 0 if b > a.
    // These fields are accounting/telemetry and must not interrupt the main business flow.
    private func _natSubClamp(a : Nat, b : Nat) : Nat = if (b > a) { 0 } else { a - b };

    // A user position can never hold more liquidity than its range, and a range never exceeds maxLiquidityPerTick.
    // Positions written before the liquidityDelta bound may break this; removing liquidity from them would pay out
    // the other LPs' share of the range, so they stay frozen.
    private func _checkUserPositionLiquidity(positionId : Nat, userPositionInfo : Types.UserPositionInfo) : Result.Result<(), Text> {
        let positionKey = "" # Int.toText(userPositionInfo.tickLower) # "_" # Int.toText(userPositionInfo.tickUpper) # "";
        let rangeLiquidity = _positionTickService.getPosition(positionKey).liquidity;
        if (userPositionInfo.liquidity > _maxLiquidityPerTick or userPositionInfo.liquidity > rangeLiquidity) {
            return #err("Inconsistent position liquidity: positionId=" # Nat.toText(positionId) # ", liquidity=" # Nat.toText(userPositionInfo.liquidity) # ", rangeLiquidity=" # Nat.toText(rangeLiquidity) # ", maxLiquidityPerTick=" # Nat.toText(_maxLiquidityPerTick));
        };
        #ok();
    };

    private func _decreaseLiquidity(owner : Principal, loArgs : Types.DecreaseLimitOrderArgs, args : Types.DecreaseLiquidityArgs) : Result.Result<{ amount0 : Nat; amount1 : Nat }, Types.Error> {
        var userPositionInfo = _positionTickService.getUserPosition(args.positionId);
        var liquidityDelta = TextUtils.toNat(args.liquidity);
        if (Nat.equal(liquidityDelta, 0)) { return #err(#InternalError("Illegal liquidity delta")); };
        if (liquidityDelta > userPositionInfo.liquidity) { return #err(#InternalError("Illegal liquidity delta")); };
        switch (_checkUserPositionLiquidity(args.positionId, userPositionInfo)) {
            case (#ok(_)) {};
            case (#err(msg)) { return #err(#InternalError(msg)); };
        };
        var collectResult = { amount0 = 0; amount1 = 0 };
        ignore switch (_removeLiquidity(args.positionId, liquidityDelta)) {
            case (#ok(result)) { result };
            case (#err(code)) { Prim.trap("Decrease liquidity failed: _removeLiquidity " # debug_show (code)); };
        };
        collectResult := switch (_collect(args.positionId)) {
            case (#ok(result)) { result };
            case (#err(code)) { Prim.trap("Decrease liquidity failed: _collect " # debug_show (code)); };
        };
        if (loArgs.removeLimitOrder) { _deleteLimitOrderByPositionId(args.positionId); };
        if (liquidityDelta == userPositionInfo.liquidity) {
            _positionTickService.deletePositionForUser(PrincipalUtils.toAddress(owner), args.positionId);
        };
        _tokenAmountService.setTokenAmount0(_natSubClamp(_tokenAmountService.getTokenAmount0(), collectResult.amount0));
        _tokenAmountService.setTokenAmount1(_natSubClamp(_tokenAmountService.getTokenAmount1(), collectResult.amount1));
        if (0 != collectResult.amount0 or 0 != collectResult.amount1) {
            if (not _tokenHolderService.deposit2(owner, _token0, collectResult.amount0, _token1, collectResult.amount1)) {
                Prim.trap("Decrease liquidity failed: tokenHolder.deposit2 owner=" # PrincipalUtils.toAddress(owner) # ", amount0=" # Nat.toText(collectResult.amount0) # ", amount1=" # Nat.toText(collectResult.amount1));
            };
        };
        return #ok({
            amount0 = collectResult.amount0;
            amount1 = collectResult.amount1;
        });
    };

    private func _removeLiquidity(positionId : Nat, liquidityDelta : Nat) : Result.Result<{ amount0 : Nat; amount1 : Nat }, Text> {
        var userPositionInfo = _positionTickService.getUserPosition(positionId);
        switch (_checkUserPositionLiquidity(positionId, userPositionInfo)) {
            case (#ok(_)) {};
            case (#err(msg)) { return #err(msg); };
        };
        var data = switch (
            _positionTickService.modifyPosition(
                _tick,
                _sqrtPriceX96,
                _liquidity,
                _feeGrowthGlobal0X128,
                _feeGrowthGlobal1X128,
                _maxLiquidityPerTick,
                _tickSpacing,
                userPositionInfo.tickLower,
                userPositionInfo.tickUpper,
                -liquidityDelta,
            )
        ) {
            case (#ok(result)) { result }; case (#err(code)) { return #err("Remove liquidity modify position failed: " # debug_show (code));};
        };
        if (data.amount0 > 0 or data.amount1 > 0) {
            return #err("Remove liquidity produced positive amounts: amount0=" # debug_show (data.amount0) # ", amount1=" # debug_show (data.amount1));
        };
        var amount0 = IntUtils.toNat(-data.amount0, 128);
        var amount1 = IntUtils.toNat(-data.amount1, 128);
        _liquidity := data.liquidityAfter;

        let positionKey = "" # Int.toText(userPositionInfo.tickLower) # "_" # Int.toText(userPositionInfo.tickUpper) # "";
        var positionInfo = _positionTickService.getPosition(positionKey);

        positionInfo := {
            liquidity = positionInfo.liquidity;
            feeGrowthInside0LastX128 = positionInfo.feeGrowthInside0LastX128;
            feeGrowthInside1LastX128 = positionInfo.feeGrowthInside1LastX128;
            tokensOwed0 = SafeUint.Uint128(positionInfo.tokensOwed0).add(SafeUint.Uint128(amount0)).val();
            tokensOwed1 = SafeUint.Uint128(positionInfo.tokensOwed1).add(SafeUint.Uint128(amount1)).val();
        };
        _positionTickService.putPosition(positionKey, positionInfo);

        let distributedFeeResult = _distributeFee(positionInfo, userPositionInfo);
        _tokenAmountService.setSwapFee0Repurchase(SafeUint.Uint128(_tokenAmountService.getSwapFee0Repurchase()).add(SafeUint.Uint128(distributedFeeResult.swapFee0Repurchase)).val());
        _tokenAmountService.setSwapFee1Repurchase(SafeUint.Uint128(_tokenAmountService.getSwapFee1Repurchase()).add(SafeUint.Uint128(distributedFeeResult.swapFee1Repurchase)).val());

        _positionTickService.putUserPosition(
            positionId,
            {
                tokensOwed0 = SafeUint.Uint128(userPositionInfo.tokensOwed0).add(SafeUint.Uint128(amount0)).add(SafeUint.Uint128(distributedFeeResult.swapFee0Lp)).val();
                tokensOwed1 = SafeUint.Uint128(userPositionInfo.tokensOwed1).add(SafeUint.Uint128(amount1)).add(SafeUint.Uint128(distributedFeeResult.swapFee1Lp)).val();
                feeGrowthInside0LastX128 = positionInfo.feeGrowthInside0LastX128;
                feeGrowthInside1LastX128 = positionInfo.feeGrowthInside1LastX128;
                liquidity = SafeUint.Uint128(userPositionInfo.liquidity).sub(SafeUint.Uint128(liquidityDelta)).val();
                tickLower = userPositionInfo.tickLower;
                tickUpper = userPositionInfo.tickUpper;
            },
        );
        return #ok({
            amount0 = amount0;
            amount1 = amount1;
        });
    };

    private func _collect(positionId : Nat) : Result.Result<{ amount0 : Nat; amount1 : Nat }, Text> {
        var userPositionInfo = _positionTickService.getUserPosition(positionId);
        let positionKey = "" # Int.toText(userPositionInfo.tickLower) # "_" # Int.toText(userPositionInfo.tickUpper) # "";
        var positionInfo = _positionTickService.getPosition(positionKey);
        var amount0Collect = if (userPositionInfo.tokensOwed0 > positionInfo.tokensOwed0) {
            _log("[WARN][_collect] tokensOwed0 invariant violated: user=" # Nat.toText(userPositionInfo.tokensOwed0) # " > position=" # Nat.toText(positionInfo.tokensOwed0) # ", positionId=" # Nat.toText(positionId));
            positionInfo.tokensOwed0;
        } else { userPositionInfo.tokensOwed0 };
        var amount1Collect = if (userPositionInfo.tokensOwed1 > positionInfo.tokensOwed1) {
            _log("[WARN][_collect] tokensOwed1 invariant violated: user=" # Nat.toText(userPositionInfo.tokensOwed1) # " > position=" # Nat.toText(positionInfo.tokensOwed1) # ", positionId=" # Nat.toText(positionId));
            positionInfo.tokensOwed1;
        } else { userPositionInfo.tokensOwed1 };
        _positionTickService.putPosition(
            positionKey,
            {
                liquidity = positionInfo.liquidity;
                feeGrowthInside0LastX128 = positionInfo.feeGrowthInside0LastX128;
                feeGrowthInside1LastX128 = positionInfo.feeGrowthInside1LastX128;
                tokensOwed0 = SafeUint.Uint128(positionInfo.tokensOwed0).sub(SafeUint.Uint128(amount0Collect)).val();
                tokensOwed1 = SafeUint.Uint128(positionInfo.tokensOwed1).sub(SafeUint.Uint128(amount1Collect)).val();
            },
        );
        _positionTickService.putUserPosition(
            positionId,
            {
                tokensOwed0 = SafeUint.Uint128(userPositionInfo.tokensOwed0).sub(SafeUint.Uint128(amount0Collect)).val();
                tokensOwed1 = SafeUint.Uint128(userPositionInfo.tokensOwed1).sub(SafeUint.Uint128(amount1Collect)).val();
                feeGrowthInside0LastX128 = positionInfo.feeGrowthInside0LastX128;
                feeGrowthInside1LastX128 = positionInfo.feeGrowthInside1LastX128;
                liquidity = userPositionInfo.liquidity;
                tickLower = userPositionInfo.tickLower;
                tickUpper = userPositionInfo.tickUpper;
            },
        );
        return #ok({
            amount0 = amount0Collect;
            amount1 = amount1Collect;
        });
    };

    private func _depositFrom(txIndex: Nat, token: Types.Token, tokenAct: TokenAdapterTypes.TokenAdapter, caller: Principal, from: Tx.Account, to: Tx.Account, amount: Nat, fee: Nat, memo: ?Blob) : async Result.Result<Nat, Types.Error> {
        func __depositFrom(): async Result.Result<Nat, Types.Error> {
            try {
                switch (await tokenAct.transferFrom({from = from; to = to; amount = amount; fee = ?fee; memo = memo; created_at_time = null })) {
                    case (#Ok(index)) {
                        switch (_txState.getTransaction(txIndex)) {
                            case (?tx) {
                                switch (tx.action) {
                                    case (#Deposit(_)) {
                                        _txState.depositTransferred(txIndex, index);
                                        if (not _tokenHolderService.deposit(caller, token, amount)) {
                                            Prim.trap("DepositFrom failed: tokenHolder.deposit caller=" # Principal.toText(caller) # ", token=" # token.address # ", amount=" # Nat.toText(amount));
                                        };
                                        _txState.depositCredited(txIndex, amount);
                                        try { _pushSwapInfoCache(txIndex); } catch (e) { _log("[WARN][_depositFrom] Push swap info cache failed: txIndex=" # Nat.toText(txIndex) # ", error=" # Error.message(e)); };
                                    };
                                    case (#OneStepSwap(_)) {
                                        _txState.oneStepSwapDepositTransferred(txIndex, index);
                                        if (not _tokenHolderService.deposit(caller, token, amount)) {
                                            Prim.trap("DepositFrom failed: tokenHolder.deposit (OneStepSwap) caller=" # Principal.toText(caller) # ", token=" # token.address # ", amount=" # Nat.toText(amount));
                                        };
                                        _txState.oneStepSwapDepositCredited(txIndex, amount);
                                    };
                                    case (_) { return #err(#InternalError("Unsupported transaction type")); };
                                };
                            };
                            case (_) { return #err(#InternalError("Transaction not found")); };
                        };
                        return #ok(amount);
                    };
                    case (#Err(msg)) {
                        let errorMsg = debug_show(msg);
                        _log("[ERROR][_depositFrom] Deposit failed: " # errorMsg);
                        _txState.delete(txIndex);
                        return #err(#InternalError(errorMsg));
                    };
                };
            } catch (e) {
                let errorMsg = Error.message(e);
                _log("[ERROR][_depositFrom] Exception occurred: " # errorMsg);
                if (Text.contains(errorMsg, #text("Unsupport method 'transferFrom'")) 
                    or Text.contains(errorMsg, #text("Unsupported method 'transferFrom'"))
                ) {
                    _txState.delete(txIndex);
                } else {
                    _txState.depositFailed(txIndex, errorMsg);
                };
                return #err(#InternalError(errorMsg));
            };
        };
        
        switch (_txState.getTransaction(txIndex)) {
            case (?tx) {
                switch (tx.action) {
                    case (#Deposit(info)) {
                        switch (info.status) {
                            case (#Created) { return await __depositFrom(); };
                            case (_) { return #err(#InternalError("Invalid deposit status: expected Created")); };
                        };
                    };
                    case (#OneStepSwap(info)) {
                        switch (info.status) {
                            case (#Created) { return await __depositFrom(); };
                            case (_) { return #err(#InternalError("Invalid one-step swap status: expected Created")); };
                        };
                    };
                    case (_) { return #err(#InternalError("Unsupported transaction type")); };
                };
            };
            case (_) {
                return #err(#InternalError("Transaction not found"));
            };
        };
    };

    private func _deposit(txIndex: Nat, token: Types.Token, tokenAct: TokenAdapterTypes.TokenAdapter, caller: Principal, from: Tx.Account, to: Tx.Account, amount: Nat, fee: Nat, memo: ?Blob) : async Result.Result<Nat, Types.Error> {
        func __deposit(): async Result.Result<Nat, Types.Error> {
            try {
                let amountDeposit = Nat.sub(amount, fee);
                switch (await tokenAct.transfer({from = from; from_subaccount = from.subaccount; to = to; amount = amountDeposit; fee = ?fee; memo = memo; created_at_time = null })) {
                    case (#Ok(index)) {
                        switch (_txState.getTransaction(txIndex)) {
                            case (?tx) {
                                switch (tx.action) {
                                    case (#Deposit(_)) {
                                        _txState.depositTransferred(txIndex, index);
                                        if (not _tokenHolderService.deposit(caller, token, amountDeposit)) {
                                            Prim.trap("Deposit failed: tokenHolder.deposit caller=" # Principal.toText(caller) # ", token=" # token.address # ", amount=" # Nat.toText(amountDeposit));
                                        };
                                        _txState.depositCredited(txIndex, amountDeposit);
                                        try { _pushSwapInfoCache(txIndex); } catch (e) { _log("[WARN][_depositFrom] Push swap info cache failed: txIndex=" # Nat.toText(txIndex) # ", error=" # Error.message(e)); };
                                    };
                                    case (#OneStepSwap(_)) {
                                        _txState.oneStepSwapDepositTransferred(txIndex, index);
                                        if (not _tokenHolderService.deposit(caller, token, amountDeposit)) {
                                            Prim.trap("Deposit failed: tokenHolder.deposit (OneStepSwap) caller=" # Principal.toText(caller) # ", token=" # token.address # ", amount=" # Nat.toText(amountDeposit));
                                        };
                                        _txState.oneStepSwapDepositCredited(txIndex, amountDeposit);
                                    };
                                    case (_) { return #err(#InternalError("Unsupported transaction type")); };
                                };
                            };
                            case (_) { return #err(#InternalError("Transaction not found")); };
                        };
                        return #ok(amountDeposit);
                    };
                    case (#Err(msg)) {
                        let errorMsg = debug_show(msg);
                        _log("[ERROR][_deposit] Deposit failed: " # errorMsg);
                        _txState.delete(txIndex);
                        return #err(#InternalError(errorMsg));
                    };
                };
            } catch (e) {
                let errorMsg = Error.message(e);
                _txState.depositFailed(txIndex, errorMsg);
                return #err(#InternalError(errorMsg));
            };
        };

        if (amount <= fee) {
            let errorMsg = "Amount less than fee";
            _txState.depositFailed(txIndex, errorMsg);
            return #err(#InternalError(errorMsg));
        };
        switch (_txState.getTransaction(txIndex)) {
            case (?tx) {
                switch (tx.action) {
                    case (#Deposit(info)) {
                        switch (info.status) {
                            case (#Created) { return await __deposit(); };
                            case (_) { return #err(#InternalError("Invalid deposit status: expected Created")); };
                        };
                    };
                    case (#OneStepSwap(info)) {
                        switch (info.status) {
                            case (#Created) { return await __deposit(); };
                            case (_) { return #err(#InternalError("Invalid one-step swap status: expected Created")); };
                        };
                    };
                    case (_) { return #err(#InternalError("Unsupported transaction type")); };
                };
            };
            case (_) {
                return #err(#InternalError("Transaction not found"));
            };
        };
    };

    private func _withdraw(txIndex: Nat, token: Types.Token, tokenAct: TokenAdapterTypes.TokenAdapter, caller: Principal, from: Tx.Account, to: Tx.Account, amount: Nat, fee: Nat, memo: ?Blob): async Result.Result<Nat, Types.Error> {
        func __withdraw(): async () {
            try {
                let amountOut = Nat.sub(amount, fee);
                switch (await tokenAct.transfer({from = from; from_subaccount = null; to = to; amount = amountOut; fee = ?fee; memo = memo; created_at_time = null})) {
                    case (#Ok(index)) { 
                        switch (_txState.getTransaction(txIndex)) {
                            case (null) { };
                            case (?_tx) { try { _pushSwapInfoCache(_txState.withdrawCompleted(txIndex, ?index)); } catch (e) { _log("[WARN][__withdraw] Push swap info cache failed: txIndex=" # Nat.toText(txIndex) # ", error=" # Error.message(e)); }; };
                        };
                    };
                    case (#Err(e)) { 
                        // The ledger explicitly rejected the transfer, so no funds left the pool: re-credit and close the tx
                        // so it cannot be refunded a second time through deleteFailedTransaction.
                        switch (_txState.getTransaction(txIndex)) {
                            case (null) { };
                            case (?_) {
                                ignore _txState.withdrawFailed(txIndex, debug_show(e));
                                switch (e) {
                                    // A duplicate means an identical transfer already landed on the ledger, so the funds did leave the pool.
                                    case (#Duplicate(_)) {
                                        _log("[ERROR][__withdraw] Ledger reported duplicate transfer, not re-crediting: txIndex=" # Nat.toText(txIndex) # ", owner=" # Principal.toText(caller) # ", token=" # token.address # ", amount=" # Nat.toText(amount) # ", error=" # debug_show(e));
                                    };
                                    case (_) {
                                        if (_tokenHolderService.deposit(caller, token, amount)) {
                                            try { _pushSwapInfoCache(txIndex); } catch (err) { _log("[WARN][__withdraw] Push swap info cache failed after re-credit: txIndex=" # Nat.toText(txIndex) # ", error=" # Error.message(err)); };
                                        } else {
                                            _log("[ERROR][__withdraw] Re-credit after rejected transfer failed: txIndex=" # Nat.toText(txIndex) # ", owner=" # Principal.toText(caller) # ", token=" # token.address # ", amount=" # Nat.toText(amount));
                                        };
                                    };
                                };
                            };
                        };
                    };
                };
            } catch (e) {
                // Check if transaction still exists before updating failure status
                switch (_txState.getTransaction(txIndex)) {
                    case (null) { _log("[WARN][__withdraw] Transaction not found when marking as failed: txIndex=" # Nat.toText(txIndex)); };
                    case (?_) { ignore _txState.withdrawFailed(txIndex, debug_show (Error.message(e))); };
                };
            };
        };

        if (amount <= fee) {
            try { _pushSwapInfoCache(_txState.withdrawCompleted(txIndex, null)); } catch (e) { _log("[WARN][_withdraw] Withdraw completion failed (amount<=fee): txIndex=" # Nat.toText(txIndex) # ", error=" # Error.message(e)); };
            return #ok(amount);
        };
        
        switch (_txState.getTransaction(txIndex)) {
            case (?tx) {
                switch (tx.action) {
                    case (#Withdraw(info)) {
                        switch (info.status) {
                            case (#CreditCompleted) {
                                // Already deducted by withdraw/withdrawToSubaccount
                                await __withdraw();
                                return #ok(amount);
                            };
                            case (#Created) {
                                // Auto-withdraw from decreaseLiquidity/claim/limitOrder — deduct now
                                if (_tokenHolderService.withdraw(caller, token, amount)) {
                                    _txState.withdrawCredited(txIndex);
                                    await __withdraw();
                                    return #ok(amount);
                                } else {
                                    _log("[INFO][_withdraw] Insufficient funds, deleting transaction: txIndex=" # Nat.toText(txIndex));
                                    _txState.delete(txIndex);
                                    return #err(#InsufficientFunds);
                                };
                            };
                            case (_) { return #err(#InternalError("Invalid withdraw status")); };
                        };
                    };
                    case (#OneStepSwap(info)) {
                        if (amount <= fee) {
                            try { _pushSwapInfoCache(_txState.withdrawCompleted(txIndex, null)); } catch (e) { _log("[WARN][_withdraw] OneStepSwap withdraw completion failed (amount<=fee): txIndex=" # Nat.toText(txIndex) # ", error=" # Error.message(e)); };
                            return #ok(amount);
                        };
                        if (_tokenHolderService.withdraw(caller, token, amount)) {
                            _txState.withdrawCredited(txIndex);
                            // Re-read transaction to get updated status after withdrawCredited
                            switch (_txState.getTransaction(txIndex)) {
                                case (?updatedTx) {
                                    switch (updatedTx.action) {
                                        case (#OneStepSwap(updatedInfo)) {
                                            switch (updatedInfo.status) {
                                                case (#WithdrawCreditCompleted) { await __withdraw(); return #ok(amount); };
                                                case (_) { _log("[ERROR][_withdraw] Invalid OneStepSwap status after credit: txIndex=" # Nat.toText(txIndex)); return #err(#InternalError("Invalid one-step swap status: expected WithdrawCreditCompleted")); };
                                            };
                                        };
                                        case (_) { _log("[ERROR][_withdraw] Transaction type changed unexpectedly: txIndex=" # Nat.toText(txIndex)); return #err(#InternalError("Transaction type changed unexpectedly")); };
                                    };
                                };
                                case (_) { _log("[ERROR][_withdraw] Transaction not found after credit: txIndex=" # Nat.toText(txIndex)); return #err(#InternalError("Transaction not found after credit")); };
                            };
                        } else {
                            _log("[INFO][_withdraw] Insufficient funds, deleting transaction: txIndex=" # Nat.toText(txIndex));
                            _txState.delete(txIndex);
                            return #err(#InsufficientFunds);
                        };
                    };
                    case (_) { return #err(#InternalError("Unsupported transaction type for withdraw")); };
                };
            };
            case (_) { return #err(#InternalError("Transaction not found")); };
        };
    };

    private func _refund(token: Types.Token, tokenAct: TokenAdapterTypes.TokenAdapter, caller: Principal, from: Tx.Account, to: Tx.Account, amount: Nat, fee: Nat, memo: ?Blob, relatedIndex: Nat): async Result.Result<Nat, Types.Error> {
        func __refund<system>() {
            ignore Timer.setTimer<system>(#nanoseconds(0), func (): async () {
                try {
                    let amountOut = Nat.sub(amount, fee);
                    switch (await tokenAct.transfer({from = from; from_subaccount = null; to = to; amount = amountOut; fee = ?fee; memo = memo; created_at_time = null})) {
                        case (#Ok(index)) {
                            let (refundTxIndex, relatedTxIndex) = _txState.refundCompleted(txIndex, index);
                            try { _pushSwapInfoCache(refundTxIndex); } catch (e) { _log("[WARN][_refund] Push swap info cache failed (refund): txIndex=" # Nat.toText(refundTxIndex) # ", error=" # Error.message(e)); };
                            // Only delete related transaction if it's actually completed
                            switch (relatedTxIndex) { 
                                case (?relatedTxIndex) { 
                                    switch (_txState.getTransaction(relatedTxIndex)) {
                                        case (?tx) {
                                            // Check if the related transaction is in a final state
                                            let isFinalState = switch (tx.action) {
                                                case (#OneStepSwap(info)) { info.status == #Completed or info.status == #Failed };
                                                case (#Deposit(info)) { info.status == #Completed or info.status == #Failed };
                                                case (#Withdraw(info)) { info.status == #Completed or info.status == #Failed };
                                                case (_) { true };
                                            };
                                            if (isFinalState) {
                                                try { _pushSwapInfoCache(relatedTxIndex); } catch (e) { _log("[WARN][_refund] Push swap info cache failed (related): txIndex=" # Nat.toText(relatedTxIndex) # ", error=" # Error.message(e)); };
                                            };
                                        };
                                        case (null) { };
                                    };
                                }; 
                                case (_) { }; 
                            };
                        };
                        case (#Err(e)) {
                            // The ledger explicitly rejected the transfer, so no funds left the pool: re-credit and close the tx
                            // so it cannot be refunded a second time through deleteFailedTransaction.
                            ignore _txState.refundFailed(txIndex, debug_show(e));
                            switch (e) {
                                // A duplicate means an identical transfer already landed on the ledger, so the funds did leave the pool.
                                case (#Duplicate(_)) {
                                    _log("[ERROR][__refund] Ledger reported duplicate transfer, not re-crediting: txIndex=" # Nat.toText(txIndex) # ", owner=" # Principal.toText(to.owner) # ", token=" # token.address # ", amount=" # Nat.toText(amount) # ", error=" # debug_show(e));
                                };
                                case (_) {
                                    if (_tokenHolderService.deposit(to.owner, token, amount)) {
                                        try { _pushSwapInfoCache(txIndex); } catch (err) { _log("[WARN][__refund] Push swap info cache failed after re-credit: txIndex=" # Nat.toText(txIndex) # ", error=" # Error.message(err)); };
                                    } else {
                                        _log("[ERROR][__refund] Re-credit after rejected transfer failed: txIndex=" # Nat.toText(txIndex) # ", owner=" # Principal.toText(to.owner) # ", token=" # token.address # ", amount=" # Nat.toText(amount));
                                    };
                                };
                            };
                        };
                    };
                } catch (e) {
                    ignore _txState.refundFailed(txIndex, debug_show (Error.message(e)));
                };
            });
        };

        if (amount <= fee) { return #err(#InternalError("Amount less than fee")); };
        let txIndex = _txState.startRefund(caller, _getCanisterId(), Principal.fromText(token.address), from, to, amount, fee, relatedIndex, token.standard);

        if (_tokenHolderService.withdraw(to.owner, token, amount)) {
            _txState.refundCredited(txIndex);
            switch (_txState.getTransaction(txIndex)) {
                case (?tx) {
                    switch (tx.action) {
                        case (#Refund(info)) {
                            switch (info.status) {
                                case (#CreditCompleted) {  
                                    __refund<system>(); 
                                    return #ok(amount);
                                };
                                case (_) { return #err(#InternalError("Invalid refund status: expected Created")); };
                            };
                        };
                        case (_) { return #err(#InternalError("Unsupported transaction type for refund")); };
                    };
                };
                case (_) { return #err(#InternalError("Transaction not found")); };
            }
        } else {
            // Nothing was debited, so the tx must not stay #Failed where deleteFailedTransaction would re-credit it.
            _log("[INFO][_refund] Insufficient balance, deleting transaction: txIndex=" # Nat.toText(txIndex));
            _txState.delete(txIndex);
            return #err(#InternalError("Insufficient balance"));
        };
    };

    private func _swap(caller: Principal, args: Types.SwapArgs) : async Result.Result<{swapAmount: Nat; effectiveAmount: Nat}, Types.Error> {
        var swapAmount = 0;
        var effectiveAmount = 0;
        try {
            var swapResult = switch (_computeSwap(args, caller, true)) {
                case (#ok(result)) { result };
                case (#err(code)) { throw Error.reject(debug_show (code)); };
            };
            if (args.zeroForOne and swapResult.amount1 < 0) {
                effectiveAmount := IntUtils.toNat(swapResult.amount0, 256);
            };
            if ((not args.zeroForOne) and swapResult.amount0 < 0) {
                effectiveAmount := IntUtils.toNat(swapResult.amount1, 256);
            };
            swapAmount := _executeSwap(args, caller, swapResult);

            let minOut = TextUtils.toNat(args.amountOutMinimum);
            if (minOut > 0 and swapAmount < minOut) {
                throw Error.reject("Slippage exceeded after swap: realized=" # Nat.toText(swapAmount) # ", required=" # Nat.toText(minOut));
            };

            ignore Timer.setTimer<system>(#nanoseconds (0), _checkLimitOrder);
            ignore Timer.setTimer<system>(#seconds (3), func() : async () { _jobService.onActivity<system>(); });
        } catch (e) {
            let msg = Error.message(e);
            _rollback("Swap failed: " # msg);
        };
        return #ok({ swapAmount = swapAmount; effectiveAmount = effectiveAmount });
    };

    private func _preSwap(args : Types.SwapArgs, operator : Principal) : Result.Result<Nat, Types.Error> {
        var swapResult = switch (_computeSwap(args, operator, false)) {
            case (#ok(result)) { result };
            case (#err(code)) { return #err(#InternalError("preswap " # debug_show (code))); };
        };
        var swapAmount = 0;
        if (args.zeroForOne and swapResult.amount1 < 0) {
            swapAmount := IntUtils.toNat(-(swapResult.amount1), 256);
        };
        if ((not args.zeroForOne) and swapResult.amount0 < 0) {
            swapAmount := IntUtils.toNat(-(swapResult.amount0), 256);
        };
        return #ok(swapAmount);
    };

    private func _preSwapForAll(args : Types.SwapArgs, operator : Principal) : Result.Result<Nat, Types.Error> {
        var swapResult = switch (_computeSwap(args, operator, false)) {
            case (#ok(result)) { result };
            case (#err(code)) { return #err(#InternalError("preswap " # debug_show (code))); };
        };
        var effectiveAmount = 0;
        var swapAmount = 0;
        if (args.zeroForOne and swapResult.amount1 < 0) {
            swapAmount := IntUtils.toNat(-(swapResult.amount1), 256);
            effectiveAmount := IntUtils.toNat(swapResult.amount0, 256);
        };
        if ((not args.zeroForOne) and swapResult.amount0 < 0) {
            swapAmount := IntUtils.toNat(-(swapResult.amount0), 256);
            effectiveAmount := IntUtils.toNat(swapResult.amount1, 256);
        };

        if (swapAmount <= 0) {
            return #err(#InternalError("The amount of input token is too small."));
        } else if (TextUtils.toInt(args.amountIn) > effectiveAmount and effectiveAmount > 0) {
            return #err(#InternalError("The maximum amount of input tokens is " # debug_show (effectiveAmount)));
        } else {
            return #ok(swapAmount);
        };
    };

    // Lowest initialized tick when zeroForOne, highest otherwise; null when no tick is initialized.
    private func _outermostInitializedTick(zeroForOne : Bool) : Result.Result<?Int, Text> {
        var outermostWord : ?Int = null;
        for ((wordPos, bits) in _positionTickService.getTickBitmaps().entries()) {
            if (bits != 0) {
                outermostWord := switch (outermostWord) {
                    case (null) { ?wordPos };
                    case (?current) { if (zeroForOne) { ?Int.min(current, wordPos) } else { ?Int.max(current, wordPos) } };
                };
            };
        };
        switch (outermostWord) {
            case (null) { return #ok(null); };
            case (?wordPos) {
                let bits = SafeUint.Uint256(Option.get(_positionTickService.getTickBitmaps().get(wordPos), 0));
                let bitResult = if (zeroForOne) { BitMath.leastSignificantBit(bits) } else { BitMath.mostSignificantBit(bits) };
                switch (bitResult) {
                    case (#ok(bitPos)) { return #ok(?((wordPos * 256 + bitPos) * _tickSpacing)); };
                    case (#err(code)) { return #err(code); };
                };
            };
        };
    };

    private func _computeSwap(args : Types.SwapArgs, operator : Principal, effective : Bool) : Result.Result<{ amount0 : Int; amount1 : Int }, Text> {
        var amountIn = TextUtils.toInt(args.amountIn);
        if (amountIn <= 0) { return #err("Illegal amountIn") };
        if (effective) {
            if (not _checkAmount(IntUtils.toNat(amountIn, 256), operator, if (args.zeroForOne) { _token0 } else { _token1 })) {
                return #err("Illegal deposit balance in pool");
            };
        };
        var sqrtPriceLimitX96 = if (args.zeroForOne) {
            SafeUint.Uint160(SqrtPriceMath.MIN_SQRT_RATIO).add(SafeUint.Uint160(1)).val();
        } else {
            SafeUint.Uint160(SqrtPriceMath.MAX_SQRT_RATIO).sub(SafeUint.Uint160(1)).val();
        };
        if (args.zeroForOne) {
            if (sqrtPriceLimitX96 >= _sqrtPriceX96 or sqrtPriceLimitX96 <= SqrtPriceMath.MIN_SQRT_RATIO) return #err("price limit out of bound");
        } else {
            if (sqrtPriceLimitX96 <= _sqrtPriceX96 or sqrtPriceLimitX96 >= SqrtPriceMath.MAX_SQRT_RATIO) return #err("price limit out of bound");
        };

        var timestamp : Nat = BlockTimestamp.blockTimestamp();
        var cache = {
            var liquidityStart : Nat = _liquidity;
            var blockTimestamp : Nat = timestamp;
            var tickCumulative : Int = 0;
            var secondsPerLiquidityCumulativeX128 : Nat = 0;
            var computedLatestObservation : Bool = false;
        };
        var state = {
            var amountSpecifiedRemaining : Int = amountIn;
            var amountCalculated : Int = 0;
            var sqrtPriceX96 : Nat = _sqrtPriceX96;
            var tick : Int = _tick;
            var feeGrowthGlobalX128 : Nat = if (args.zeroForOne) {
                _feeGrowthGlobal0X128;
            } else { _feeGrowthGlobal1X128 };
            var protocolFee : Nat = 0;
            var liquidity : Nat = cache.liquidityStart;
        };
        var feeAmount = 0;
        var outermostTick : ?Int = null;
        var outermostTickLoaded = false;

        // continue swapping as long as we haven't used the entire input/output and haven't reached the price limit
        label swapLoop while (Int.notEqual(state.amountSpecifiedRemaining, 0) and Int.notEqual(state.sqrtPriceX96, sqrtPriceLimitX96)) {
            // With zero liquidity and no initialized tick left to cross, every remaining step moves zero amounts.
            // Only the read-only path may stop here; an effective swap must still move the price to the limit.
            if ((not effective) and state.liquidity == 0) {
                if (not outermostTickLoaded) {
                    outermostTick := switch (_outermostInitializedTick(args.zeroForOne)) {
                        case (#ok(result)) { result };
                        case (#err(code)) { return #err("find outermost initialized tick failed: " # debug_show (code)); };
                    };
                    outermostTickLoaded := true;
                };
                let hasTickAhead = switch (outermostTick) {
                    case (null) { false };
                    case (?tick) { if (args.zeroForOne) { tick <= state.tick } else { tick > state.tick } };
                };
                if (not hasTickAhead) { break swapLoop; };
            };
            var nextInitializedTickWithinOneWord = switch (
                TickBitmap.nextInitializedTickWithinOneWord(
                    _positionTickService.getTickBitmaps(),
                    SafeInt.Int24(state.tick),
                    SafeInt.Int24(_tickSpacing),
                    args.zeroForOne,
                )
            ) {
                case (#ok(result)) { result };
                case (#err(code)) {
                    return #err("get next initialized tick within one word failed: " # debug_show (code));
                };
            };
            var step = {
                var sqrtPriceNextX96 : Nat = 0;
                var tickNext : Int = nextInitializedTickWithinOneWord.next;
                var initialized : Bool = nextInitializedTickWithinOneWord.initialized;
                var sqrtPriceStartX96 : Nat = state.sqrtPriceX96;
                var amountIn : Nat = 0;
                var amountOut : Nat = 0;
                var feeAmount : Nat = 0;
            };
            // ensure that we do not overshoot the min/max tick, as the tick bitmap is not aware of these bounds
            if (step.tickNext < Tick.MIN_TICK) {
                step.tickNext := Tick.MIN_TICK;
            } else if (step.tickNext > Tick.MAX_TICK) {
                step.tickNext := Tick.MAX_TICK;
            };
            // get the price for the next tick
            step.sqrtPriceNextX96 := switch (TickMath.getSqrtRatioAtTick(SafeInt.Int24(step.tickNext))) {
                case (#ok(r)) { r };
                case (#err(code)) {
                    return #err("get sqrt ratio at tick failed: " # debug_show (code));
                };
            };
            // compute values to swap to the target tick, price limit, or point where input/output amount is exhausted
            var sqrtPrice = if (args.zeroForOne) {
                if (step.sqrtPriceNextX96 < sqrtPriceLimitX96) {
                    sqrtPriceLimitX96;
                } else { step.sqrtPriceNextX96 };
            } else {
                if (step.sqrtPriceNextX96 > sqrtPriceLimitX96) {
                    sqrtPriceLimitX96;
                } else { step.sqrtPriceNextX96 };
            };
            var computeSwapStep = switch (
                SwapMath.computeSwapStep(
                    SafeUint.Uint160(state.sqrtPriceX96),
                    SafeUint.Uint160(sqrtPrice),
                    SafeUint.Uint128(state.liquidity),
                    SafeInt.Int256(state.amountSpecifiedRemaining),
                    SafeUint.Uint24(_fee),
                )
            ) {
                case (#ok(result)) { result };
                case (#err(code)) {
                    return #err("compute swap step failed: " # debug_show (code));
                };
            };
            state.sqrtPriceX96 := computeSwapStep.sqrtRatioNextX96;
            step.amountIn := computeSwapStep.amountIn;
            step.amountOut := computeSwapStep.amountOut;
            step.feeAmount := computeSwapStep.feeAmount;

            if (effective) {
                feeAmount := feeAmount + computeSwapStep.feeAmount;
            };

            state.amountSpecifiedRemaining := SafeInt.Int256(state.amountSpecifiedRemaining).sub(SafeInt.Int256(IntUtils.toInt(step.amountIn + step.feeAmount, 256))).val();
            state.amountCalculated := SafeInt.Int256(state.amountCalculated).sub(SafeInt.Int256(IntUtils.toInt(step.amountOut, 256))).val();
            // update global fee tracker
            if (state.liquidity > 0) {
                state.feeGrowthGlobalX128 := state.feeGrowthGlobalX128 + FullMath.mulDiv(SafeUint.Uint256(step.feeAmount), SafeUint.Uint256(FixedPoint128.Q128), SafeUint.Uint256(state.liquidity));
            };

            // shift tick if we reached the next price
            if (state.sqrtPriceX96 == step.sqrtPriceNextX96) {
                // if the tick is initialized, run the tick transition
                if (step.initialized) {
                    // crosses an initialized tick
                    var crossedTick = Tick.cross(
                        _positionTickService.getTicks(),
                        SafeInt.Int24(step.tickNext),
                        SafeUint.Uint256(if (args.zeroForOne) { state.feeGrowthGlobalX128 } else { _feeGrowthGlobal0X128 }),
                        SafeUint.Uint256(if (args.zeroForOne) { _feeGrowthGlobal1X128 } else { state.feeGrowthGlobalX128 }),
                        SafeUint.Uint160(cache.secondsPerLiquidityCumulativeX128),
                        SafeInt.Int56(cache.tickCumulative),
                        SafeUint.Uint32(cache.blockTimestamp),
                    );
                    var liquidityNet : Int = crossedTick.liquidityNet;

                    if (effective) {
                        _positionTickService.putTick(Int.toText(step.tickNext), crossedTick);
                    };

                    // if we're moving leftward, we interpret liquidityNet as the opposite sign safe because liquidityNet cannot be type(int128).min
                    if (args.zeroForOne) liquidityNet := -liquidityNet;
                    state.liquidity := switch (LiquidityMath.addDelta(SafeUint.Uint128(state.liquidity), SafeInt.Int128(liquidityNet))) {
                        case (#ok(result)) { result };
                        case (#err(code)) {
                            return #err("liquidity add delta failed: " # debug_show (code));
                        };
                    };
                };
                state.tick := if (args.zeroForOne) { step.tickNext - 1 } else {
                    step.tickNext;
                };
            } else if (state.sqrtPriceX96 != step.sqrtPriceStartX96) {
                // recompute unless we're on a lower tick boundary (i.e. already transitioned ticks), and haven't moved
                state.tick := switch (TickMath.getTickAtSqrtRatio(SafeUint.Uint160(state.sqrtPriceX96))) {
                    case (#ok(r)) { r };
                    case (#err(code)) {
                        return #err("get tick at sqrt ratio failed: " # debug_show (code));
                    };
                };
            };
        };

        let resultAmount0 : Int = if (args.zeroForOne) {
            SafeInt.Int256(amountIn).sub(SafeInt.Int256(state.amountSpecifiedRemaining)).val()
        } else {
            state.amountCalculated
        };
        let resultAmount1 : Int = if (args.zeroForOne) {
            state.amountCalculated
        } else {
            SafeInt.Int256(amountIn).sub(SafeInt.Int256(state.amountSpecifiedRemaining)).val()
        };

        if (effective) {
            // _executeSwap only debits the caller's input when the output is > 0, so committing a
            // zero-output swap would move price/tick/fee growth without charging anyone.
            // Callers must roll this #err back (they do, via _rollback): putTick writes above
            // have already mutated state.
            let swapAmountOut : Nat = if (args.zeroForOne) {
                if (resultAmount1 < 0) { IntUtils.toNat(-(resultAmount1), 256) } else { 0 }
            } else {
                if (resultAmount0 < 0) { IntUtils.toNat(-(resultAmount0), 256) } else { 0 }
            };
            if (swapAmountOut == 0) {
                return #err("Swap output is zero");
            };

            // update the price
            _sqrtPriceX96 := state.sqrtPriceX96;
            // update tick if it changed
            if (_tick != state.tick) {
                _tick := state.tick;
            };
            // update liquidity if it changed
            if (cache.liquidityStart != state.liquidity) _liquidity := state.liquidity;
            // update global fee growth
            if (args.zeroForOne) {
                _feeGrowthGlobal0X128 := state.feeGrowthGlobalX128;
            } else { _feeGrowthGlobal1X128 := state.feeGrowthGlobalX128 };
        };
        return #ok({ amount0 = resultAmount0; amount1 = resultAmount1 });
    };

    private func _executeSwap(args: Types.SwapArgs, caller: Principal, swapResult: { amount0: Int; amount1: Int }) : Nat {
        var swapAmount = 0;
        if (args.zeroForOne and swapResult.amount1 < 0) {
            swapAmount := IntUtils.toNat(-(swapResult.amount1), 256);
            let amountIn = IntUtils.toNat(swapResult.amount0, 256);
            _tokenAmountService.setTokenAmount0(SafeUint.Uint256(_tokenAmountService.getTokenAmount0()).add(SafeUint.Uint256(amountIn)).val());
            _tokenAmountService.setTokenAmount1(_natSubClamp(_tokenAmountService.getTokenAmount1(), swapAmount));
            if (not _tokenHolderService.swap(caller, _token0, amountIn, _token1, swapAmount)) {
                Prim.trap("Swap failed: tokenHolder.swap (zeroForOne) caller=" # Principal.toText(caller) # ", amountIn=" # Nat.toText(amountIn) # ", amountOut=" # Nat.toText(swapAmount));
            };
        };
        if ((not args.zeroForOne) and swapResult.amount0 < 0) {
            swapAmount := IntUtils.toNat(-(swapResult.amount0), 256);
            let amountIn = IntUtils.toNat(swapResult.amount1, 256);
            _tokenAmountService.setTokenAmount0(_natSubClamp(_tokenAmountService.getTokenAmount0(), swapAmount));
            _tokenAmountService.setTokenAmount1(SafeUint.Uint256(_tokenAmountService.getTokenAmount1()).add(SafeUint.Uint256(amountIn)).val());
            if (not _tokenHolderService.swap(caller, _token1, amountIn, _token0, swapAmount)) {
                Prim.trap("Swap failed: tokenHolder.swap (oneForZero) caller=" # Principal.toText(caller) # ", amountIn=" # Nat.toText(amountIn) # ", amountOut=" # Nat.toText(swapAmount));
            };
        };
        return swapAmount;
    };

    private func _refreshIncome(positionId : Nat) : Result.Result<{ tokensOwed0 : Nat; tokensOwed1 : Nat }, Text> {
        var userPositionInfo = _positionTickService.getUserPosition(positionId);
        ignore switch (
            _positionTickService.modifyPosition(
                _tick,
                _sqrtPriceX96,
                _liquidity,
                _feeGrowthGlobal0X128,
                _feeGrowthGlobal1X128,
                _maxLiquidityPerTick,
                _tickSpacing,
                userPositionInfo.tickLower,
                userPositionInfo.tickUpper,
                0,
            )
        ) {
            case (#ok(result)) { result };
            case (#err(code)) {
                return #err("refresh income failed: " # debug_show (code));
            };
        };
        let positionKey = "" # Int.toText(userPositionInfo.tickLower) # "_" # Int.toText(userPositionInfo.tickUpper) # "";
        var positionInfo = _positionTickService.getPosition(positionKey);
        let distributedFeeResult = _distributeFee(positionInfo, userPositionInfo);

        return #ok({
            tokensOwed0 = SafeUint.Uint128(userPositionInfo.tokensOwed0).add(SafeUint.Uint128(distributedFeeResult.swapFee0Lp)).val();
            tokensOwed1 = SafeUint.Uint128(userPositionInfo.tokensOwed1).add(SafeUint.Uint128(distributedFeeResult.swapFee1Lp)).val();
        });
    };

    // feeGrowthInside only grows modulo 2^256, so the current value is below the snapshot after wrapping past 0.
    // Fee growth inside a range can never exceed the global fee growth; a larger delta means the snapshot
    // is inconsistent with the current ticks, so credit 0 instead.
    private func _feeGrowthDelta(current : Nat, last : Nat, feeGrowthGlobal : Nat) : SafeUint.Uint256 {
        let delta = SafeUint.Uint256(current).sub(SafeUint.Uint256(last));
        if (delta.val() > feeGrowthGlobal) { SafeUint.Uint256(0) } else { delta };
    };

    private func _distributeFee(positionInfo : Types.PositionInfo, userPositionInfo : Types.UserPositionInfo) : {
        swapFee0Repurchase : Nat;
        swapFee1Repurchase : Nat;
        swapFee0Lp : Nat;
        swapFee1Lp : Nat;
    } {
        let feeGrowthDelta0 = _feeGrowthDelta(positionInfo.feeGrowthInside0LastX128, userPositionInfo.feeGrowthInside0LastX128, _feeGrowthGlobal0X128);
        var swapFee0Total = SafeUint.Uint128(
            FullMath.mulDiv(
                feeGrowthDelta0,
                SafeUint.Uint256(userPositionInfo.liquidity),
                SafeUint.Uint256(FixedPoint128.Q128),
            )
        ).val();
        // var swapFee0Repurchase = 0;
        var swapFee0Repurchase = SafeUint.Uint128(swapFee0Total).mul(SafeUint.Uint128(2)).div(SafeUint.Uint128(10)).val();
        var swapFee0Lp = if (swapFee0Total > swapFee0Repurchase) {
            SafeUint.Uint128(swapFee0Total).sub(SafeUint.Uint128(swapFee0Repurchase)).val();
        } else { swapFee0Repurchase := 0; swapFee0Total };
        let feeGrowthDelta1 = _feeGrowthDelta(positionInfo.feeGrowthInside1LastX128, userPositionInfo.feeGrowthInside1LastX128, _feeGrowthGlobal1X128);
        var swapFee1Total = SafeUint.Uint128(
            FullMath.mulDiv(
                feeGrowthDelta1,
                SafeUint.Uint256(userPositionInfo.liquidity),
                SafeUint.Uint256(FixedPoint128.Q128),
            )
        ).val();
        // var swapFee1Repurchase = 0;
        var swapFee1Repurchase = SafeUint.Uint128(swapFee1Total).mul(SafeUint.Uint128(2)).div(SafeUint.Uint128(10)).val();
        var swapFee1Lp = if (swapFee1Total > swapFee1Repurchase) {
            SafeUint.Uint128(swapFee1Total).sub(SafeUint.Uint128(swapFee1Repurchase)).val();
        } else { swapFee1Repurchase := 0; swapFee1Total };

        return {
            swapFee0Repurchase = swapFee0Repurchase;
            swapFee1Repurchase = swapFee1Repurchase;
            swapFee0Lp = swapFee0Lp;
            swapFee1Lp = swapFee1Lp;
        };
    };

    private func _pushSwapInfoCache(txIndex: Nat) : () {
        let tx = _txState.getTransaction(txIndex);
        switch (tx) {
            case (null) { _log("[WARN][_pushSwapInfoCache] Transaction not found: txIndex=" # Nat.toText(txIndex)); return; };
            case (?tx) {
                _swapRecordService.addRecord({
                    txInfo = tx;
                    currentLiquidity = _liquidity;
                    currentTick = _tick;
                    currentSqrtPriceX96 = _sqrtPriceX96;
                    poolFee = _fee;
                });
                _txState.delete(txIndex);
            }
        };
    };

    private func _submit(): async () {};
    private func _rollback(msg: Text) : () { Prim.trap(msg); };


    private func _validateAndSelectToken(tokenAddress: Text, providedFee: Nat) : Result.Result<{
        token: Types.Token; tokenPrincipal: Principal; tokenAct: TokenAdapterTypes.TokenAdapter; fee: Nat;
    }, Types.Error> {
        if (tokenAddress != _token0.address and tokenAddress != _token1.address) { 
            return #err(#UnsupportedToken(tokenAddress)); 
        };
        let (token, tokenPrincipal, tokenAct, fee) = if (Text.equal(tokenAddress, _token0.address)) {
            (_token0, _getToken0Principal(), _token0Act, _token0Fee);
        } else {
            (_token1, _getToken1Principal(), _token1Act, _token1Fee);
        };
        if (not Nat.equal(fee, providedFee)) { 
            return #err(#InternalError("Wrong fee cache (expected: " # debug_show(fee) # ", received: " # debug_show(providedFee) # "), please try later")); 
        };
        return #ok({ token = token; tokenPrincipal = tokenPrincipal; tokenAct = tokenAct; fee = fee });
    };

    public shared ({ caller }) func deposit(args : Types.DepositArgs) : async Result.Result<Nat, Types.Error> {
        _assertAccessible(caller);
        _assertNotAnonymous(caller);
        if (not _isTradingAllowed(caller)) { return #err(_withdrawOnlyError()); };

        let tokenInfo = switch (_validateAndSelectToken(args.token, args.fee)) { case (#ok(info)) { info }; case (#err(e)) { return #err(e); }; };
        let token = tokenInfo.token;
        let tokenPrincipal = tokenInfo.tokenPrincipal;
        let tokenAct = tokenInfo.tokenAct;
        
        if (Text.notEqual(token.standard, "ICP") and Text.notEqual(token.standard, "ICRC1") and Text.notEqual(token.standard, "ICRC2")) {
            return #err(#InternalError("Illegal token standard: " # debug_show (token.standard)));
        };
        var canisterId = Principal.fromActor(this);
        var subaccount : ?Blob = Option.make(AccountUtils.principalToBlob(caller));
        if (Option.isNull(subaccount)) {
            return #err(#InternalError("Subaccount cannot be null"));
        };
        if (not (args.amount > 0)) { return #err(#InternalError("Input amount should be greater than 0")) };
        if (not (args.amount > args.fee)) { return #err(#InternalError("Input amount should be greater than fee")) };

        let from = { owner = canisterId; subaccount = subaccount; };
        let to = { owner = canisterId; subaccount = null }; 

        let txIndex = _txState.startDeposit(caller, canisterId, tokenPrincipal, from, to, args.amount - args.fee, args.fee, token.standard);
        return await _deposit(txIndex, token, tokenAct, caller, from, to, args.amount, args.fee, ?PoolUtils.natToBlob(txIndex));
    };

    public shared ({ caller }) func depositFrom(args : Types.DepositArgs) : async Result.Result<Nat, Types.Error> {
        _assertAccessible(caller);
        _assertNotAnonymous(caller);
        if (not _isTradingAllowed(caller)) { return #err(_withdrawOnlyError()); };

        let tokenInfo = switch (_validateAndSelectToken(args.token, args.fee)) { case (#ok(info)) { info }; case (#err(e)) { return #err(e); }; };
        let token = tokenInfo.token;
        let tokenPrincipal = tokenInfo.tokenPrincipal;
        let tokenAct = tokenInfo.tokenAct;

        var canisterId = Principal.fromActor(this);
        if (Principal.equal(caller, canisterId)) { return #err(#InternalError("Caller and canister id cannot be the same")); };
        if (not (args.amount > 0)) { return #err(#InternalError("Input amount should be greater than 0")) };
        if (not (args.amount > args.fee)) { return #err(#InternalError("Input amount should be greater than fee")) };

        let from = {owner = caller; subaccount = null;};
        let to = { owner = canisterId; subaccount = null }; 
        let amount = args.amount;

        let txIndex = _txState.startDeposit(caller, canisterId, tokenPrincipal, from, to, amount, args.fee, token.standard);
        let memo = ?PoolUtils.natToBlob(txIndex);
        return await _depositFrom(txIndex, token, tokenAct, caller, from, to, amount, args.fee, memo);
    };

    public shared ({ caller }) func withdraw(args : Types.WithdrawArgs) : async Result.Result<Nat, Types.Error> {
        _assertAccessible(caller);
        _assertNotAnonymous(caller);

        let tokenInfo = switch (_validateAndSelectToken(args.token, args.fee)) { case (#ok(info)) { info }; case (#err(e)) { return #err(e); }; };
        let token = tokenInfo.token;
        let tokenPrincipal = tokenInfo.tokenPrincipal;
        let fee = tokenInfo.fee;
        var canisterId = _getCanisterId();
        var balance : Nat = _tokenHolderService.getBalance(caller, token);
        if (not (balance > 0)) { return #err(#InsufficientFunds) };
        if (not (args.amount > 0)) { return #err(#InternalError("Amount cannot be 0")); };
        if (args.amount > balance) { return #err(#InsufficientFunds) };
        if (not (args.amount > fee)) { return #err(#InsufficientFunds) };

        if (not _tokenHolderService.withdraw(caller, token, args.amount)) {
            return #err(#InsufficientFunds);
        };
        let from = {owner = canisterId; subaccount = null;};
        let to = { owner = caller; subaccount = null };
        let txIndex = _txState.startWithdraw(caller, canisterId, tokenPrincipal, from, to, args.amount, args.fee, token.standard);
        _txState.withdrawCredited(txIndex);
        _enqueueWithdraw<system>(txIndex, token, caller, from, to, args.amount, args.fee, ?PoolUtils.natToBlob(txIndex));
        return #ok(args.amount);
    };

    public shared ({ caller }) func withdrawToSubaccount(args : Types.WithdrawToSubaccountArgs) : async Result.Result<Nat, Types.Error> {
        _assertAccessible(caller);
        _assertNotAnonymous(caller);

        let tokenInfo = switch (_validateAndSelectToken(args.token, args.fee)) { case (#ok(info)) { info }; case (#err(e)) { return #err(e); }; };
        let token = tokenInfo.token;
        let tokenPrincipal = tokenInfo.tokenPrincipal;
        let fee = tokenInfo.fee;
        if (Text.notEqual(token.standard, "ICP") and Text.notEqual(token.standard, "ICRC1") and Text.notEqual(token.standard, "ICRC2")) {
            return #err(#InternalError("Withdraw to subaccount is not supported for token standard " # token.standard));
        };
        if (args.subaccount.size() != 32) { return #err(#InternalError("Invalid subaccount: must be 32 bytes")); };
        var canisterId = Principal.fromActor(this);
        var balance : Nat = _tokenHolderService.getBalance(caller, token);
        if (not (balance > 0)) { return #err(#InsufficientFunds) };
        if (not (args.amount > 0)) { return #err(#InternalError("Amount cannot be 0")); };
        if (args.amount > balance) { return #err(#InsufficientFunds) };
        if (not (args.amount > fee)) { return #err(#InsufficientFunds) };
        if (not _tokenHolderService.withdraw(caller, token, args.amount)) {
            return #err(#InsufficientFunds);
        };
        let from = {owner = canisterId; subaccount = null;};
        let to = { owner = caller; subaccount = ?args.subaccount };

        let txIndex = _txState.startWithdraw(caller, canisterId, tokenPrincipal, from, to, args.amount, args.fee, token.standard);
        _txState.withdrawCredited(txIndex);
        _enqueueWithdraw<system>(txIndex, token, caller, from, to, args.amount, args.fee, ?PoolUtils.natToBlob(txIndex));
        return #ok(args.amount);
    };

    public shared ({ caller }) func depositAllAndMint(args : Types.DepositAndMintArgs) : async Result.Result<Nat, Types.Error> {
        _assertAccessible(caller);
        _checkAdminPermission(caller);
        if (not _isTradingAllowed(caller)) { return #err(_withdrawOnlyError()); };
        if (_isBlacklisted(args.positionOwner)) { return #err(_blacklistedError(args.positionOwner)); };
        if (not _checkUserPositionLimit()) {
            return #err(#InternalError("Number of user position exceeds limit"));
        };
        if ((args.tickLower >= args.tickUpper) or (args.tickLower < Tick.MIN_TICK) or (args.tickUpper > Tick.MAX_TICK)) {
            return #err(#InternalError("Illegal tick number"));
        };
        if (Text.notEqual(_token0.standard, "ICP") and Text.notEqual(_token0.standard, "ICRC1") and Text.notEqual(_token0.standard, "ICRC2")) {
            return #err(#InternalError("Illegal token0 standard: " # debug_show (_token0.standard)));
        };
        if (Text.notEqual(_token1.standard, "ICP") and Text.notEqual(_token1.standard, "ICRC1") and Text.notEqual(_token1.standard, "ICRC2")) {
            return #err(#InternalError("Illegal token1 standard: " # debug_show (_token1.standard)));
        };
        var fee0 = _token0Fee;
        var fee1 = _token1Fee;
        if (not Nat.equal(fee0, args.fee0)) {
            return #err(#InternalError("Wrong fee0 cache, please try later"));
        };
        if (not Nat.equal(fee1, args.fee1)) {
            return #err(#InternalError("Wrong fee1 cache, please try later"));
        };
        var canisterId = Principal.fromActor(this);
        var subaccount : ?Blob = Option.make(AccountUtils.principalToBlob(args.positionOwner));
        if (Option.isNull(subaccount)) {
            return #err(#InternalError("Subaccount cannot be null"));
        };
        let from = {owner = canisterId; subaccount = subaccount;};
        let to = { owner = canisterId; subaccount = null };

        if (args.amount0 > 0) {
            if (args.amount0 > args.fee0) {
                let txIndex = _txState.startDeposit(caller, canisterId, _getToken0Principal(), from, to, args.amount0 - args.fee0, args.fee0, _token0.standard);
                let memo = ?PoolUtils.natToBlob(txIndex);
                let result = await _deposit(txIndex, _token0, _token0Act, args.positionOwner, from, to, args.amount0, args.fee0, memo);
                switch (result) {
                    case (#ok(_)) {};
                    case (#err(e)) { return #err(e); };
                };
            };
        };

        if (args.amount1 > 0) {
            if (args.amount1 > args.fee1) {
                let txIndex = _txState.startDeposit(caller, canisterId, _getToken1Principal(), from, to, args.amount1 - args.fee1, args.fee1, _token1.standard);
                let memo = ?PoolUtils.natToBlob(txIndex);
                let result = await _deposit(txIndex, _token1, _token1Act, args.positionOwner, from, to, args.amount1, args.fee1, memo);
                switch (result) {
                    case (#ok(_)) {};
                    case (#err(e)) { return #err(e); };
                };
            };
        };

        // Submit the above message to prevent an incorrect rollback of the token holder balance when a trap occurs below.
        await _submit();

        var amount0Desired = SafeUint.Uint256(TextUtils.toNat(args.amount0Desired));
        var amount1Desired = SafeUint.Uint256(TextUtils.toNat(args.amount1Desired));
        let unusedBalance = _tokenHolderService.getBalances(args.positionOwner);
        let (amount0, amount1) = (unusedBalance.balance0, unusedBalance.balance1);

        if (_tick < args.tickLower) {
            if (amount0 == 0) { throw Error.reject("Insufficient funds of token0"); };
            if (amount0Desired.val() == 0 or amount0Desired.val() > amount0) {
                throw Error.reject("Balance of token0: " # debug_show (amount0) # " is less than amount0Desired");
            };
        } else if (_tick < args.tickUpper) {
            if (amount0 == 0) { throw Error.reject("Insufficient funds of token0"); };
            if (amount1 == 0) { throw Error.reject("Insufficient funds of token1"); };
            if (amount0Desired.val() == 0 or amount0Desired.val() > amount0) {
                throw Error.reject("Balance of token0: " # debug_show (amount0) # " is less than amount0Desired");
            };
            if (amount1Desired.val() == 0 or amount1Desired.val() > amount1) {
                throw Error.reject("Balance of token1: " # debug_show (amount1) # " is less than amount1Desired");
            };
        } else {
            if (amount1 == 0) { throw Error.reject("Insufficient funds of token1"); };
            if (amount1Desired.val() == 0 or amount1Desired.val() > amount1) {
                throw Error.reject("Balance of token1: " # debug_show (amount1) # " is less than amount1Desired");
            };
        };
        
        let positionId = _nextPositionId;
        _nextPositionId := _nextPositionId + 1;
        
        try {
            let txIndex = _txState.startAddLiquidity(caller, _getCanisterId(), _getToken0WithPrincipal(), _getToken1WithPrincipal(), amount0Desired.val(), amount1Desired.val(), positionId);
            
            var addResult = switch (_addLiquidity(args.tickLower, args.tickUpper, amount0Desired, amount1Desired)) {
                case (#ok(result)) { result };
                case (#err(code)) {
                    ignore _txState.addLiquidityFailed(txIndex, debug_show(code));
                    throw Error.reject("auto mint " # debug_show (code));
                };
            };
            var positionInfo = _positionTickService.getPosition("" # Int.toText(args.tickLower) # "_" # Int.toText(args.tickUpper) # "");
            _positionTickService.addPositionForUser(
                PrincipalUtils.toAddress(args.positionOwner),
                positionId,
                {
                    tickLower = args.tickLower;
                    tickUpper = args.tickUpper;
                    liquidity = addResult.liquidityDelta;
                    feeGrowthInside0LastX128 = positionInfo.feeGrowthInside0LastX128;
                    feeGrowthInside1LastX128 = positionInfo.feeGrowthInside1LastX128;
                    tokensOwed0 = 0;
                    tokensOwed1 = 0;
                },
            );
            _tokenAmountService.setTokenAmount0(SafeUint.Uint256(_tokenAmountService.getTokenAmount0()).add(SafeUint.Uint256(addResult.amount0)).val());
            _tokenAmountService.setTokenAmount1(SafeUint.Uint256(_tokenAmountService.getTokenAmount1()).add(SafeUint.Uint256(addResult.amount1)).val());
            if (not _tokenHolderService.withdraw2(args.positionOwner, _token0, addResult.amount0, _token1, addResult.amount1)) {
                throw Error.reject("tokenHolder.withdraw2 failed: positionOwner=" # Principal.toText(args.positionOwner) # ", amount0=" # Nat.toText(addResult.amount0) # ", amount1=" # Nat.toText(addResult.amount1));
            };

            switch (_txState.getTransaction(txIndex)) {
                case (null) { _log("[WARN][depositAllAndMint] Transaction not found after mint: txIndex=" # Nat.toText(txIndex)); };
                case (?_tx) { try { _pushSwapInfoCache(_txState.addLiquidityCompleted(txIndex, addResult.amount0, addResult.amount1, addResult.liquidityDelta)); } catch (e) { _log("[WARN][depositAllAndMint] Push swap info cache failed: txIndex=" # Nat.toText(txIndex) # ", error=" # Error.message(e)); }; };
            };
        } catch (e) {
            _rollback("DepositAllAndMint.mint failed: " # Error.message(e));
        };

        return #ok(positionId);
    };

    public shared({ caller }) func depositFromAndSwap(args: Types.DepositAndSwapArgs) : async Result.Result<Nat, Types.Error> {
        _assertAccessible(caller);
        _assertNotAnonymous(caller);
        if (not _isTradingAllowed(caller)) { return #err(_withdrawOnlyError()); };

        let (fee0, fee1) = (_token0Fee, _token1Fee);
        let (tokenIn, tokenInWithPrincipal, tokenInAct, feeIn, tokenOut, tokenOutWithPrincipal,feeOut) = if (args.zeroForOne) {
            (_token0, _getToken0WithPrincipal(), _token0Act, fee0, _token1, _getToken1WithPrincipal(), fee1)
        } else {
            (_token1, _getToken1WithPrincipal(), _token1Act, fee1, _token0, _getToken0WithPrincipal(), fee0)
        };
        if (not Nat.equal(feeIn, args.tokenInFee)) {
            return #err(#InternalError("Wrong fee cache (expected: " # Nat.toText(feeIn) # ", received: " # Nat.toText(args.tokenInFee) # "), please try later"));
        };
        if (not Nat.equal(feeOut, args.tokenOutFee)) {
            return #err(#InternalError("Wrong fee cache (expected: " # Nat.toText(feeOut) # ", received: " # Nat.toText(args.tokenOutFee) # "), please try later"));
        };
        if (args.amountIn == "0") { return #err(#InternalError("Amount in cannot be 0")); };

        let amountIn: Nat = TextUtils.toNat(args.amountIn);
        if (not (amountIn > feeIn)) { return #err(#InternalError("Input amount should be greater than fee")) };
        let canisterId = _getCanisterId();

        let txIndex = _txState.startOneStepSwap(caller, canisterId, tokenInWithPrincipal, tokenOutWithPrincipal, amountIn, TextUtils.toNat(args.amountOutMinimum), feeIn, feeOut, caller, null);
        let memo = ?PoolUtils.natToBlob(txIndex);

        switch(await _depositFrom(txIndex, tokenIn, tokenInAct, caller, { owner = caller; subaccount = null }, { owner = canisterId; subaccount = null }, amountIn, feeIn, memo)) {
            case (#ok(depositAmount)) {
                let swapArgs = { amountIn = Nat.toText(depositAmount); amountOutMinimum = args.amountOutMinimum; zeroForOne = args.zeroForOne; };
                // If slippage is over range, refund the token
                var checkFailedMsg = "";
                var checkPassed = if (TextUtils.toInt(args.amountOutMinimum) > 0) {
                    switch (_preSwap(swapArgs, caller)) {
                        case (#ok(result)) {
                            if (result < TextUtils.toInt(args.amountOutMinimum)) {
                                checkFailedMsg := "minimum amount requirement not met: expected minimum " # args.amountOutMinimum # ", available amount " # Nat.toText(result);
                                false;
                            } else { true; };
                        };
                        case (#err(code)) { checkFailedMsg := debug_show(code); false; };
                    };
                } else { true; };
                if(not checkPassed) {
                    _txState.oneStepSwapSwapFailed(txIndex, checkFailedMsg);
                    ignore _refund<system>(tokenIn, tokenInAct, caller, { owner = canisterId; subaccount = null }, { owner = caller; subaccount = null }, depositAmount, feeIn, memo, txIndex);
                    return #err(#InternalError("Slippage check failed: " # checkFailedMsg));
                };
                _txState.oneStepSwapPreSwapCompleted(txIndex);

                try {
                    switch(await _swap(caller, swapArgs)) {
                        case (#ok(swapResult)) {
                            _txState.oneStepSwapSwapCompleted(txIndex, swapResult.swapAmount, swapResult.effectiveAmount);
                            _enqueueWithdraw<system>(txIndex, tokenOut, caller, { owner = canisterId; subaccount = null }, { owner = caller; subaccount = null }, swapResult.swapAmount, feeOut, memo);
                            if(depositAmount > swapResult.effectiveAmount) {
                                let refundAmount = depositAmount - swapResult.effectiveAmount;
                                ignore _refund<system>(tokenIn, tokenInAct, caller, { owner = canisterId; subaccount = null }, { owner = caller; subaccount = null }, refundAmount, feeIn, memo, txIndex);
                            };
                            return #ok(swapResult.swapAmount);
                        };
                        case (#err(e)) {
                            _txState.oneStepSwapSwapFailed(txIndex, "Swap failed:" # debug_show(e));
                            ignore _refund<system>(tokenIn, tokenInAct, caller, { owner = canisterId; subaccount = null }, { owner = caller; subaccount = null }, depositAmount, feeIn, memo, txIndex);
                            return #err(e);
                        };
                    };
                } catch (e) {
                    _txState.oneStepSwapSwapFailed(txIndex, "Swap trapped: " # Error.message(e));
                    ignore _refund<system>(tokenIn, tokenInAct, caller, { owner = canisterId; subaccount = null }, { owner = caller; subaccount = null }, depositAmount, feeIn, memo, txIndex);
                    return #err(#InternalError("Swap trapped: " # Error.message(e)));
                };
            };
            case (#err(e)) { return #err(e); };
        };
    };

    public shared({ caller }) func depositAndSwap(args: Types.DepositAndSwapArgs) : async Result.Result<Nat, Types.Error> {
        _assertAccessible(caller);
        _assertNotAnonymous(caller);
        if (not _isTradingAllowed(caller)) { return #err(_withdrawOnlyError()); };

        let (fee0, fee1) = (_token0Fee, _token1Fee);
        let (tokenIn, tokenInWithPrincipal, tokenInAct, feeIn, tokenOut, tokenOutWithPrincipal,feeOut) = if (args.zeroForOne) {
            (_token0, _getToken0WithPrincipal(), _token0Act, fee0, _token1, _getToken1WithPrincipal(), fee1)
        } else {
            (_token1, _getToken1WithPrincipal(), _token1Act, fee1, _token0, _getToken0WithPrincipal(), fee0)
        };
        if (not Nat.equal(feeIn, args.tokenInFee)) { 
            return #err(#InternalError("Wrong fee cache (expected: " # Nat.toText(feeIn) # ", received: " # Nat.toText(args.tokenInFee) # "), please try later")); 
        };
        if (not Nat.equal(feeOut, args.tokenOutFee)) { 
            return #err(#InternalError("Wrong fee cache (expected: " # Nat.toText(feeOut) # ", received: " # Nat.toText(args.tokenOutFee) # "), please try later")); 
        };
        if (args.amountIn == "0") { return #err(#InternalError("Amount in cannot be 0")); };

        let amountIn: Nat = TextUtils.toNat(args.amountIn);
        if (not (amountIn > feeIn)) { return #err(#InternalError("Input amount should be greater than fee")) };

        let subaccount = Option.make(AccountUtils.principalToBlob(caller));
        let canisterId = _getCanisterId();

        let txIndex = _txState.startOneStepSwap(caller, canisterId, tokenInWithPrincipal, tokenOutWithPrincipal, amountIn, TextUtils.toNat(args.amountOutMinimum), feeIn, feeOut, caller, ?AccountUtils.principalToBlob(caller));
        
        let depositFrom = { owner = canisterId; subaccount = subaccount };
        let depositTo = { owner = canisterId; subaccount = null };
        let memo = ?PoolUtils.natToBlob(txIndex);
        
        let amountInDeposit: Nat = amountIn + feeIn;
        switch(await _deposit(txIndex, tokenIn, tokenInAct, caller, depositFrom, depositTo, amountInDeposit, feeIn, memo)) {
            case (#ok(depositAmount)) {
                let swapArgs = { amountIn = Nat.toText(depositAmount); amountOutMinimum = args.amountOutMinimum; zeroForOne = args.zeroForOne; };
                // If slippage is over range, refund the token
                if (TextUtils.toInt(args.amountOutMinimum) > 0) {
                    var checkFailedMsg = "";
                    var checkPassed = if (TextUtils.toInt(args.amountOutMinimum) > 0) {
                        switch (_preSwap(swapArgs, caller)) {
                            case (#ok(result)) {
                                if (result < TextUtils.toInt(args.amountOutMinimum)) {
                                    checkFailedMsg := "minimum amount requirement not met: expected minimum " # args.amountOutMinimum # ", available amount " # Nat.toText(result); false;
                                } else { true; };
                            };
                            case (#err(code)) { checkFailedMsg := debug_show(code); false; };
                        };
                    } else { true; };
                    if(not checkPassed) {
                        _txState.oneStepSwapSwapFailed(txIndex, checkFailedMsg);
                        ignore _refund<system>(tokenIn, tokenInAct, caller, { owner = canisterId; subaccount = null }, { owner = caller; subaccount = null }, depositAmount, feeIn, memo, txIndex);
                        return #err(#InternalError("Slippage check failed: " # checkFailedMsg));
                    };
                };
                _txState.oneStepSwapPreSwapCompleted(txIndex);

                try {
                    switch(await _swap(caller, swapArgs)) {
                        case (#ok(swapResult)) {
                            _txState.oneStepSwapSwapCompleted(txIndex, swapResult.swapAmount, swapResult.effectiveAmount);
                            _enqueueWithdraw<system>(txIndex, tokenOut, caller, { owner = canisterId; subaccount = null }, { owner = caller; subaccount = null }, swapResult.swapAmount, feeOut, memo);
                            if(depositAmount > swapResult.effectiveAmount) {
                                ignore _refund<system>(tokenIn, tokenInAct, caller, { owner = canisterId; subaccount = null }, { owner = caller; subaccount = null }, depositAmount - swapResult.effectiveAmount, feeIn, memo, txIndex);
                            };
                            return #ok(swapResult.swapAmount);
                        };
                        case (#err(e)) {
                            _txState.oneStepSwapSwapFailed(txIndex, "Swap failed:" # debug_show(e));
                            ignore _refund<system>(tokenIn, tokenInAct, caller, { owner = canisterId; subaccount = null }, { owner = caller; subaccount = null }, depositAmount, feeIn, memo, txIndex);
                            return #err(e);
                        };
                    };
                } catch (e) {
                    _txState.oneStepSwapSwapFailed(txIndex, "Swap trapped: " # Error.message(e));
                    ignore _refund<system>(tokenIn, tokenInAct, caller, { owner = canisterId; subaccount = null }, { owner = caller; subaccount = null }, depositAmount, feeIn, memo, txIndex);
                    return #err(#InternalError("Swap trapped: " # Error.message(e)));
                };
            };
            case (#err(e)) { return #err(#InternalError("Swap failed: " # debug_show(e))); };
        };
    };

    public shared (msg) func mint(args : Types.MintArgs) : async Result.Result<Nat, Types.Error> {
        _assertAccessible(msg.caller);
        _assertNotAnonymous(msg.caller);
        if (not _isTradingAllowed(msg.caller)) { return #err(_withdrawOnlyError()); };

        if (not _checkUserPositionLimit()) { return #err(#InternalError("Number of user position exceeds limit")); };
        var amount0Desired = SafeUint.Uint256(TextUtils.toNat(args.amount0Desired));
        var amount1Desired = SafeUint.Uint256(TextUtils.toNat(args.amount1Desired));
        if (Nat.equal(amount0Desired.val(), 0) and Nat.equal(amount1Desired.val(), 0)) { return #err(#InternalError("Amount desired cannot be both 0")); };

        if (not _checkAmounts(amount0Desired.val(), amount1Desired.val(), msg.caller)) {
            var accountBalance : TokenHolder.AccountBalance = _tokenHolderService.getBalances(msg.caller);
            return #err(#InternalError("Illegal balance in pool. " 
                # "amount0Desired=" # debug_show (amount0Desired.val()) # ", amount1Desired=" # debug_show (amount1Desired.val())
                # ". amount0Balance=" # debug_show (accountBalance.balance0) # ", amount1Balance=" # debug_show (accountBalance.balance1)
            ));
        };
        
        try {
            let positionId = _nextPositionId;
            _nextPositionId := _nextPositionId + 1;
            let (token0Fee, token1Fee) = (_token0Fee, _token1Fee);

            let txIndex = _txState.startAddLiquidity(msg.caller, _getCanisterId(), _getToken0WithPrincipal(), _getToken1WithPrincipal(), amount0Desired.val(), amount1Desired.val(), positionId);
            
            var addResult = switch (_addLiquidity(args.tickLower, args.tickUpper, amount0Desired, amount1Desired)) {
                case (#ok(result)) { result; };
                case (#err(code)) { 
                    ignore _txState.addLiquidityFailed(txIndex, debug_show(code));
                    throw Error.reject("mint " # debug_show (code)); 
                };
            };
            // check actualAmount
            if (addResult.amount0 > amount0Desired.val() or addResult.amount1 > amount1Desired.val()) {
                // throw error to rollback
                throw Error.reject("Illegal balance in pool. " 
                # "amount0Desired=" # debug_show (amount0Desired.val()) # ", amount1Desired=" # debug_show (amount1Desired.val())
                # ". actualAmount0=" # debug_show (addResult.amount0) # ", actualAmount1=" # debug_show (addResult.amount1));
            };
            // check liquidity
            if (addResult.liquidityDelta == 0) { throw Error.reject("Liquidity amount can not be 0."); };

            var positionInfo = _positionTickService.getPosition("" # Int.toText(args.tickLower) # "_" # Int.toText(args.tickUpper) # "");
            _positionTickService.addPositionForUser(
                PrincipalUtils.toAddress(msg.caller),
                positionId,
                {
                    tickLower = args.tickLower;
                    tickUpper = args.tickUpper;
                    liquidity = addResult.liquidityDelta;
                    feeGrowthInside0LastX128 = positionInfo.feeGrowthInside0LastX128;
                    feeGrowthInside1LastX128 = positionInfo.feeGrowthInside1LastX128;
                    tokensOwed0 = 0;
                    tokensOwed1 = 0;
                },
            );
            _tokenAmountService.setTokenAmount0(SafeUint.Uint256(_tokenAmountService.getTokenAmount0()).add(SafeUint.Uint256(addResult.amount0)).val());
            _tokenAmountService.setTokenAmount1(SafeUint.Uint256(_tokenAmountService.getTokenAmount1()).add(SafeUint.Uint256(addResult.amount1)).val());
            if (not _tokenHolderService.withdraw2(msg.caller, _token0, addResult.amount0, _token1, addResult.amount1)) {
                throw Error.reject("tokenHolder.withdraw2 failed: caller=" # Principal.toText(msg.caller) # ", amount0=" # Nat.toText(addResult.amount0) # ", amount1=" # Nat.toText(addResult.amount1));
            };

            switch (_txState.getTransaction(txIndex)) {
                case (null) { _log("[WARN][mint] Transaction not found after addLiquidity: txIndex=" # Nat.toText(txIndex)); };
                case (?_tx) { try { _pushSwapInfoCache(_txState.addLiquidityCompleted(txIndex, addResult.amount0, addResult.amount1, addResult.liquidityDelta)); } catch (e) { _log("[WARN][mint] Push swap info cache failed: txIndex=" # Nat.toText(txIndex) # ", error=" # Error.message(e)); }; };
            };

            // Check if there are unused tokens that need to be refunded
            if (amount0Desired.val() > addResult.amount0) {
                let amount0Refund = amount0Desired.val() - addResult.amount0;
                ignore _refund<system>(_token0, _token0Act, msg.caller, { owner = _getCanisterId(); subaccount = null }, { owner = msg.caller; subaccount = null }, amount0Refund, token0Fee, ?PoolUtils.natToBlob(txIndex), txIndex);
            };
            if (amount1Desired.val() > addResult.amount1) {
                let amount1Refund = amount1Desired.val() - addResult.amount1;
                ignore _refund<system>(_token1, _token1Act, msg.caller, { owner = _getCanisterId(); subaccount = null }, { owner = msg.caller; subaccount = null }, amount1Refund, token1Fee, ?PoolUtils.natToBlob(txIndex), txIndex);
            };

            ignore Timer.setTimer<system>(#nanoseconds (0), func() : async () { ignore await _positionIndexAct.addPoolToUser(msg.caller); });
            ignore Timer.setTimer<system>(#seconds (3), func() : async () { _jobService.onActivity<system>(); });
            return #ok(positionId);
        } catch (e) {
            _rollback("mint failed: " # Error.message(e));
            return #err(#InternalError("Mint failed: " # Error.message(e)));
        };
    };

    public shared (msg) func addLimitOrder(args : Types.LimitOrderArgs) : async Result.Result<Bool, Types.Error> {
        _assertAccessible(msg.caller);
        _assertNotAnonymous(msg.caller);
        if (not _isTradingAllowed(msg.caller)) { return #err(_withdrawOnlyError()); };

        if (not _isLimitOrderAvailable) { return #err(#InternalError("Limit order is not available")); };
        if (not _positionTickService.checkUserPositionIdByOwner(PrincipalUtils.toAddress(msg.caller), args.positionId)) {
            return #err(#InternalError("Check operator failed"));
        };
        if (_hasActiveLimitOrder(args.positionId)) {
            return #err(#InternalError("Position already has an active limit order"));
        };
        var tickCurrent = _tick;
        var tickLimit = args.tickLimit;
        var userPositionInfo = _positionTickService.getUserPosition(args.positionId);
        var tickLower = userPositionInfo.tickLower;
        var tickUpper = userPositionInfo.tickUpper;
        if (tickLimit > tickUpper or tickLimit < tickLower) {
            return #err(#InternalError("Invalid tickLimit: " # "tickLimit=" # debug_show (tickLimit) # ", tickLower=" # debug_show (tickLower) # ", tickUpper=" # debug_show (tickUpper) ));
        };
        var tokenAmount = switch (_positionTickService.getTokenAmountByLiquidity(
            _sqrtPriceX96, tickLower, tickUpper, userPositionInfo.liquidity
        )) {
            case (#ok(result)) { result };
            case (#err(code)) { return #err(#InternalError(code)); };
        };

        let txIndex = _txState.startAddLimitOrder(msg.caller, _getCanisterId(), args.positionId, _getToken0WithPrincipal(), _getToken1WithPrincipal(), tokenAmount.amount0, tokenAmount.amount1, tickLimit);

        var timestamp = Int.abs(Time.now());
        if (tickCurrent < tickLower and tickLimit > tickLower and tickLimit <= tickUpper) {
            _upperLimitOrders.put({ timestamp = timestamp; tickLimit = tickLimit; }, { userPositionId = args.positionId; owner = msg.caller; token0InAmount = tokenAmount.amount0; token1InAmount = tokenAmount.amount1; });
            switch (_txState.getTransaction(txIndex)) {
                case (null) { _log("[WARN][addLimitOrder] Transaction not found (upper): txIndex=" # Nat.toText(txIndex)); };
                case (?_tx) { try { _pushSwapInfoCache(_txState.addLimitOrderCompleted(txIndex)); } catch (e) { _log("[WARN][addLimitOrder] Push swap info cache failed (upper): txIndex=" # Nat.toText(txIndex) # ", error=" # Error.message(e)); }; };
            };
            return #ok(true);
        } else if (tickCurrent > tickUpper and tickLimit < tickUpper and tickLimit >= tickLower) {
            _lowerLimitOrders.put({ timestamp = timestamp; tickLimit = tickLimit; }, { userPositionId = args.positionId; owner = msg.caller; token0InAmount = tokenAmount.amount0; token1InAmount = tokenAmount.amount1; });
            switch (_txState.getTransaction(txIndex)) {
                case (null) { _log("[WARN][addLimitOrder] Transaction not found (lower): txIndex=" # Nat.toText(txIndex)); };
                case (?_tx) { try { _pushSwapInfoCache(_txState.addLimitOrderCompleted(txIndex)); } catch (e) { _log("[WARN][addLimitOrder] Push swap info cache failed (lower): txIndex=" # Nat.toText(txIndex) # ", error=" # Error.message(e)); }; };
            };
            return #ok(true);
        } else {
            _txState.delete(txIndex);
            return #err(#InternalError("Invalid price range."));
        };
    };

    public shared (msg) func removeLimitOrder(positionId : Nat) : async Result.Result<Bool, Types.Error> {
        _assertAccessible(msg.caller);
        _assertNotAnonymous(msg.caller);

        if (not _positionTickService.checkUserPositionIdByOwner(PrincipalUtils.toAddress(msg.caller), positionId)) {
            return #err(#InternalError("Caller is not owner"));
        };
        let txIndex = _txState.startRemoveLimitOrder(msg.caller, _getCanisterId(), positionId, _getToken0WithPrincipal(), _getToken1WithPrincipal());
        
        var deletedEntry : ?(Types.LimitOrderType, Types.LimitOrderKey, Types.LimitOrderValue) = null;
        // Try to remove from both upper and lower order lists
        label ul {
            for ((key, value) in RBTree.iter(_upperLimitOrders.share(), #fwd)) {
                if (value.userPositionId == positionId) {
                    deletedEntry := ?(#Upper, key, value);
                    _upperLimitOrders.delete(key);
                    _txState.removeLimitOrderDeleted(txIndex, value.token0InAmount, value.token1InAmount, key.tickLimit);
                    break ul;
                };
            };
        };
        if (Option.isNull(deletedEntry)) {
            label ll {
                for ((key, value) in RBTree.iter(_lowerLimitOrders.share(), #fwd)) {
                    if (value.userPositionId == positionId) {
                        deletedEntry := ?(#Lower, key, value);
                        _lowerLimitOrders.delete(key);
                        _txState.removeLimitOrderDeleted(txIndex, value.token0InAmount, value.token1InAmount, key.tickLimit);
                        break ll;
                    };
                };
            };
        };
        if (Option.isNull(deletedEntry)) {
            _txState.delete(txIndex);
            return #err(#InternalError("Limit order not found"));
        };

        var userPositionInfo = _positionTickService.getUserPosition(positionId);
        switch (_decreaseLiquidity(
            msg.caller,
            { removeLimitOrder = false; },
            { positionId = positionId; liquidity = Nat.toText(userPositionInfo.liquidity); }
        )) {
            case (#ok(result)) {
                switch (_txState.getTransaction(txIndex)) {
                    case (null) { _log("[WARN][removeLimitOrder] Transaction not found: txIndex=" # Nat.toText(txIndex)); };
                    case (?_tx) {
                        try { _pushSwapInfoCache(_txState.removeLimitOrderCompleted(txIndex, result.amount0, result.amount1)); } catch (e) { _log("[WARN][removeLimitOrder] Push swap info cache failed (removeLimitOrder): txIndex=" # Nat.toText(txIndex) # ", error=" # Error.message(e)); };
                        try { _pushSwapInfoCache(_txState.createCompletedDecreaseLiquidity(msg.caller, _getCanisterId(), positionId, _getToken0WithPrincipal(), _getToken1WithPrincipal(), userPositionInfo.liquidity, result.amount0, result.amount1)); } catch (e) { _log("[WARN][removeLimitOrder] Push swap info cache failed (decreaseLiquidity): txIndex=" # Nat.toText(txIndex) # ", error=" # Error.message(e)); };
                    };
                };
                // auto withdraw
                if(result.amount0 > _token0Fee){
                    let txIndex = _txState.startWithdraw(msg.caller, _getCanisterId(), _getToken0Principal(), { owner = _getCanisterId(); subaccount = null }, { owner = msg.caller; subaccount = null }, result.amount0, _token0Fee, _token0.standard);
                    _enqueueWithdraw<system>(txIndex, _token0, msg.caller, { owner = _getCanisterId(); subaccount = null }, { owner = msg.caller; subaccount = null }, result.amount0, _token0Fee, ?PoolUtils.natToBlob(txIndex));
                };
                if(result.amount1 > _token1Fee){
                    let txIndex = _txState.startWithdraw(msg.caller, _getCanisterId(), _getToken1Principal(), { owner = _getCanisterId(); subaccount = null }, { owner = msg.caller; subaccount = null }, result.amount1, _token1Fee, _token1.standard);
                    _enqueueWithdraw<system>(txIndex, _token1, msg.caller, { owner = _getCanisterId(); subaccount = null }, { owner = msg.caller; subaccount = null }, result.amount1, _token1Fee, ?PoolUtils.natToBlob(txIndex));
                };
                return #ok(true);
            };
            case (#err(code)) {
                // Restore deleted order to RBTree
                switch (deletedEntry) {
                    case (?(#Upper, key, value)) { _upperLimitOrders.put(key, value); };
                    case (?(#Lower, key, value)) { _lowerLimitOrders.put(key, value); };
                    case null {};
                };
                _txState.removeLimitOrderFailed(txIndex, debug_show(code));
                return #err(code);
            };
        };
    };

    public shared (msg) func increaseLiquidity(args : Types.IncreaseLiquidityArgs) : async Result.Result<Nat, Types.Error> {
        _assertAccessible(msg.caller);
        _assertNotAnonymous(msg.caller);
        if (not _isTradingAllowed(msg.caller)) { return #err(_withdrawOnlyError()); };

        if (not _positionTickService.checkUserPositionIdByOwner(PrincipalUtils.toAddress(msg.caller), args.positionId)) {
            return #err(#InternalError("Check operator failed"));
        };
        // Check if position already has an active order
        if (_hasActiveLimitOrder(args.positionId)) {
            return #err(#InternalError("Active limit order can not be increased"));
        };
        var amount0Desired = SafeUint.Uint256(TextUtils.toNat(args.amount0Desired));
        var amount1Desired = SafeUint.Uint256(TextUtils.toNat(args.amount1Desired));
        if (Nat.equal(amount0Desired.val(), 0) and Nat.equal(amount1Desired.val(), 0)) { return #err(#InternalError("Amount desired cannot be both 0")); };

        if (not _checkAmounts(amount0Desired.val(), amount1Desired.val(), msg.caller)) {
            var accountBalance : TokenHolder.AccountBalance = _tokenHolderService.getBalances(msg.caller);
            return #err(#InternalError("Illegal balance in pool. " 
                # "amount0Desired=" # debug_show (amount0Desired.val()) # ", amount1Desired=" # debug_show (amount1Desired.val())
                # ". amount0Balance=" # debug_show (accountBalance.balance0) # ", amount1Balance=" # debug_show (accountBalance.balance1)
            ));
        };

        try {
            let txIndex = _txState.startAddLiquidity(msg.caller, _getCanisterId(), _getToken0WithPrincipal(), _getToken1WithPrincipal(), amount0Desired.val(), amount1Desired.val(), args.positionId);

            let (token0Fee, token1Fee) = (_token0Fee, _token1Fee);
            var userPositionInfo = _positionTickService.getUserPosition(args.positionId);
            var addResult = switch (_addLiquidity(userPositionInfo.tickLower, userPositionInfo.tickUpper, amount0Desired, amount1Desired)) {
                case (#ok(result)) { result };
                case (#err(code)) { throw Error.reject("increaseLiquidity " # debug_show (code)); };
            };

            // check actualAmount
            if (addResult.amount0 > amount0Desired.val() or addResult.amount1  > amount1Desired.val()) {
                // throw error to rollback
                throw Error.reject("illegal balance in pool. " 
                # "amount0Desired=" # debug_show (amount0Desired.val()) 
                # ", amount1Desired=" # debug_show (amount1Desired.val())
                # ". actualAmount0=" # debug_show (addResult.amount0) 
                # ", actualAmount1=" # debug_show (addResult.amount1));
            };

            var positionInfo = _positionTickService.getPosition("" # Int.toText(userPositionInfo.tickLower) # "_" # Int.toText(userPositionInfo.tickUpper) # "");
            let distributedFeeResult = _distributeFee(positionInfo, userPositionInfo);
            _tokenAmountService.setSwapFee0Repurchase(SafeUint.Uint128(_tokenAmountService.getSwapFee0Repurchase()).add(SafeUint.Uint128(distributedFeeResult.swapFee0Repurchase)).val());
            _tokenAmountService.setSwapFee1Repurchase(SafeUint.Uint128(_tokenAmountService.getSwapFee1Repurchase()).add(SafeUint.Uint128(distributedFeeResult.swapFee1Repurchase)).val());
            _positionTickService.putUserPosition(
                args.positionId,
                {
                    tickLower = userPositionInfo.tickLower;
                    tickUpper = userPositionInfo.tickUpper;
                    liquidity = SafeUint.Uint128(userPositionInfo.liquidity).add(SafeUint.Uint128(addResult.liquidityDelta)).val();
                    feeGrowthInside0LastX128 = positionInfo.feeGrowthInside0LastX128;
                    feeGrowthInside1LastX128 = positionInfo.feeGrowthInside1LastX128;
                    tokensOwed0 = SafeUint.Uint128(userPositionInfo.tokensOwed0).add(SafeUint.Uint128(distributedFeeResult.swapFee0Lp)).val();
                    tokensOwed1 = SafeUint.Uint128(userPositionInfo.tokensOwed1).add(SafeUint.Uint128(distributedFeeResult.swapFee1Lp)).val();
                },
            );
            _tokenAmountService.setTokenAmount0(SafeUint.Uint256(_tokenAmountService.getTokenAmount0()).add(SafeUint.Uint256(addResult.amount0)).val());
            _tokenAmountService.setTokenAmount1(SafeUint.Uint256(_tokenAmountService.getTokenAmount1()).add(SafeUint.Uint256(addResult.amount1)).val());
            if (not _tokenHolderService.withdraw2(msg.caller, _token0, addResult.amount0, _token1, addResult.amount1)) {
                throw Error.reject("tokenHolder.withdraw2 failed: caller=" # Principal.toText(msg.caller) # ", amount0=" # Nat.toText(addResult.amount0) # ", amount1=" # Nat.toText(addResult.amount1));
            };

            switch (_txState.getTransaction(txIndex)) {
                case (null) { _log("[WARN][increaseLiquidity] Transaction not found after mint: txIndex=" # Nat.toText(txIndex)); };
                case (?_tx) { try { _pushSwapInfoCache(_txState.addLiquidityCompleted(txIndex, addResult.amount0, addResult.amount1, addResult.liquidityDelta)); } catch (e) { _log("[WARN][increaseLiquidity] Push swap info cache failed: txIndex=" # Nat.toText(txIndex) # ", error=" # Error.message(e)); }; };
            };

            // Check if there are unused tokens that need to be refunded
            if (amount0Desired.val() > addResult.amount0) {
                let amount0Refund = amount0Desired.val() - addResult.amount0;
                ignore _refund<system>(_token0, _token0Act, msg.caller, { owner = _getCanisterId(); subaccount = null }, { owner = msg.caller; subaccount = null }, amount0Refund, token0Fee, ?PoolUtils.natToBlob(txIndex), txIndex);
            };
            if (amount1Desired.val() > addResult.amount1) {
                let amount1Refund = amount1Desired.val() - addResult.amount1;
                ignore _refund<system>(_token1, _token1Act, msg.caller, { owner = _getCanisterId(); subaccount = null }, { owner = msg.caller; subaccount = null }, amount1Refund, token1Fee, ?PoolUtils.natToBlob(txIndex), txIndex);
            };
            ignore Timer.setTimer<system>(#seconds (3), func() : async () { _jobService.onActivity<system>(); });
        } catch (e) {
            _rollback("increase liquidity failed: " # Error.message(e));
        };

        return #ok(args.positionId);
    };

    public shared (msg) func decreaseLiquidity(args : Types.DecreaseLiquidityArgs) : async Result.Result<{ amount0 : Nat; amount1 : Nat }, Types.Error> {
        _assertAccessible(msg.caller);
        _assertNotAnonymous(msg.caller);

        if (not _positionTickService.checkUserPositionIdByOwner(PrincipalUtils.toAddress(msg.caller), args.positionId)) {
            return #err(#InternalError("Check operator failed"));
        };
        // Check if position already has an active order
        if (_hasActiveLimitOrder(args.positionId)) {
            return #err(#InternalError("Active limit order can not be decreased"));
        };
        let (token0, token1) = (_getToken0WithPrincipal(), _getToken1WithPrincipal());

        let txIndex = _txState.startDecreaseLiquidity(msg.caller, _getCanisterId(), args.positionId, token0, token1, TextUtils.toNat(args.liquidity));

        let result = _decreaseLiquidity(msg.caller, { removeLimitOrder = true; }, args);
        switch (result) {
            case (#ok(res)) {
                switch (_txState.getTransaction(txIndex)) {
                    case (null) { _log("[WARN][decreaseLiquidity] Transaction not found: txIndex=" # Nat.toText(txIndex)); };
                    case (?_tx) { try { _pushSwapInfoCache(_txState.decreaseLiquidityCompleted(txIndex, res.amount0, res.amount1)); } catch (e) { _log("[WARN][decreaseLiquidity] Push swap info cache failed: txIndex=" # Nat.toText(txIndex) # ", error=" # Error.message(e)); }; };
                };
                
                // auto withdraw
                if(res.amount0 > _token0Fee){
                    let txIndex = _txState.startWithdraw(msg.caller, _getCanisterId(), _getToken0Principal(), { owner = _getCanisterId(); subaccount = null }, { owner = msg.caller; subaccount = null }, res.amount0, _token0Fee, _token0.standard);
                    _enqueueWithdraw<system>(txIndex, _token0, msg.caller, { owner = _getCanisterId(); subaccount = null }, { owner = msg.caller; subaccount = null }, res.amount0, _token0Fee, ?PoolUtils.natToBlob(txIndex));
                };
                if(res.amount1 > _token1Fee){
                    let txIndex = _txState.startWithdraw(msg.caller, _getCanisterId(), _getToken1Principal(), { owner = _getCanisterId(); subaccount = null }, { owner = msg.caller; subaccount = null }, res.amount1, _token1Fee, _token1.standard);
                    _enqueueWithdraw<system>(txIndex, _token1, msg.caller, { owner = _getCanisterId(); subaccount = null }, { owner = msg.caller; subaccount = null }, res.amount1, _token1Fee, ?PoolUtils.natToBlob(txIndex));
                };
            };
            case (#err(err)) { ignore _txState.decreaseLiquidityFailed(txIndex, debug_show(err)); };
        };

        ignore Timer.setTimer<system>(#nanoseconds (0), func() : async () { if (not _hasUserPosition(msg.caller)) { ignore await _positionIndexAct.removePoolFromUser(msg.caller); } });
        ignore Timer.setTimer<system>(#seconds (3), func() : async () { _jobService.onActivity<system>(); });
        return result;
    };

    private func _claim<system>(caller : Principal, positionId : Nat, toSubaccount : ?Blob) : async Result.Result<{ amount0 : Nat; amount1 : Nat }, Types.Error> {
        if (not _positionTickService.checkUserPositionIdByOwner(PrincipalUtils.toAddress(caller), positionId)) {
            return #err(#InternalError("Check operator failed"));
        };
        var userPositionInfo = _positionTickService.getUserPosition(positionId);
        var collectResult = { amount0 = 0; amount1 = 0 };
        let txIndex = _txState.startClaim(caller, _getCanisterId(), positionId, _getToken0WithPrincipal(), _getToken1WithPrincipal());
        try {
            if (userPositionInfo.liquidity > 0) {
                ignore switch (_removeLiquidity(positionId, 0)) {
                    case (#ok(result)) { result };
                    case (#err(code)) { throw Error.reject("claim " # debug_show (code)); };
                };
            };
            collectResult := switch (_collect(positionId)) {
                case (#ok(result)) { result };
                case (#err(code)) { throw Error.reject("claim " # debug_show (code)); };
            };
            _tokenAmountService.setTokenAmount0(_natSubClamp(_tokenAmountService.getTokenAmount0(), collectResult.amount0));
            _tokenAmountService.setTokenAmount1(_natSubClamp(_tokenAmountService.getTokenAmount1(), collectResult.amount1));
            if (0 != collectResult.amount0 or 0 != collectResult.amount1) {
                if (not _tokenHolderService.deposit2(caller, _token0, collectResult.amount0, _token1, collectResult.amount1)) {
                    throw Error.reject("tokenHolder.deposit2 failed: caller=" # Principal.toText(caller) # ", amount0=" # Nat.toText(collectResult.amount0) # ", amount1=" # Nat.toText(collectResult.amount1));
                };
            };

            switch (_txState.getTransaction(txIndex)) {
                case (null) { _log("[WARN][claim] Transaction not found: txIndex=" # Nat.toText(txIndex)); };
                case (?_tx) { try { _pushSwapInfoCache(_txState.claimCompleted(txIndex, collectResult.amount0, collectResult.amount1)); } catch (e) { _log("[WARN][claim] Push swap info cache failed: txIndex=" # Nat.toText(txIndex) # ", error=" # Error.message(e)); }; };
            };
            
            // auto withdraw
            let to = { owner = caller; subaccount = toSubaccount };
            if(collectResult.amount0 > 0){
                let txIndex = _txState.startWithdraw(caller, _getCanisterId(), _getToken0Principal(), { owner = _getCanisterId(); subaccount = null }, to, collectResult.amount0, _token0Fee, _token0.standard);
                _enqueueWithdraw<system>(txIndex, _token0, caller, { owner = _getCanisterId(); subaccount = null }, to, collectResult.amount0, _token0Fee, ?PoolUtils.natToBlob(txIndex));
            };
            if(collectResult.amount1 > 0){
                let txIndex = _txState.startWithdraw(caller, _getCanisterId(), _getToken1Principal(), { owner = _getCanisterId(); subaccount = null }, to, collectResult.amount1, _token1Fee, _token1.standard);
                _enqueueWithdraw<system>(txIndex, _token1, caller, { owner = _getCanisterId(); subaccount = null }, to, collectResult.amount1, _token1Fee, ?PoolUtils.natToBlob(txIndex));
            };
        } catch (e) {
            _rollback("claim failed: " # Error.message(e));
        };

        ignore Timer.setTimer<system>(#nanoseconds (0), func() : async () { _jobService.onActivity<system>(); });
        return #ok({
            amount0 = collectResult.amount0;
            amount1 = collectResult.amount1;
        });
    };

    public shared (msg) func claim(args : Types.ClaimArgs) : async Result.Result<{ amount0 : Nat; amount1 : Nat }, Types.Error> {
        _assertAccessible(msg.caller);
        _assertNotAnonymous(msg.caller);
        return await _claim<system>(msg.caller, args.positionId, null);
    };

    public shared (msg) func claimToSubaccount(args : Types.ClaimToSubaccountArgs) : async Result.Result<{ amount0 : Nat; amount1 : Nat }, Types.Error> {
        _assertAccessible(msg.caller);
        _assertNotAnonymous(msg.caller);
        return await _claim<system>(msg.caller, args.positionId, ?args.subaccount);
    };

    public shared (msg) func swap(args : Types.SwapArgs) : async Result.Result<Nat, Types.Error> {
        _assertAccessible(msg.caller);
        _assertNotAnonymous(msg.caller);
        if (not _isTradingAllowed(msg.caller)) { return #err(_withdrawOnlyError()); };

        let (tokenInWithPrincipal, tokenOutWithPrincipal) = if (args.zeroForOne) { 
            (_getToken0WithPrincipal(), _getToken1WithPrincipal()) 
        } else { 
            (_getToken1WithPrincipal(), _getToken0WithPrincipal()) 
        };
        if (TextUtils.toInt(args.amountOutMinimum) > 0) {
            var preCheckAmount = switch (_preSwap(args, msg.caller)) {
                case (#ok(result)) { result };
                case (#err(code)) { return #err(#InternalError("Slippage check failed: " # debug_show (code))); };
            };
            if (preCheckAmount < TextUtils.toInt(args.amountOutMinimum)) { return #err(#InternalError("Slippage is over range, please withdraw your unused token")); };
        };

        var swapAmount = 0;

        let txIndex = _txState.startSwap(msg.caller, _getCanisterId(), tokenInWithPrincipal, tokenOutWithPrincipal, TextUtils.toNat(args.amountIn));
        try {
            var swapResult = switch (_computeSwap(args, msg.caller, true)) {
                case (#ok(result)) { result }; case (#err(code)) { throw Error.reject("swap " # debug_show (code)); };
            };
            swapAmount := _executeSwap(args, msg.caller, swapResult);
            
            try { _pushSwapInfoCache(_txState.swapCompleted(txIndex, swapAmount)); } catch (e) { _log("[WARN][_swap] Swap completion failed: txIndex=" # Nat.toText(txIndex) # ", error=" # Error.message(e)); };
        } catch (e) {
            _rollback("swap failed: " # Error.message(e));
        };

        // set a one-time timer to remove limit order automatically  
        ignore Timer.setTimer<system>(#nanoseconds (0), _checkLimitOrder);
        ignore Timer.setTimer<system>(#seconds (3), func() : async () { _jobService.onActivity<system>(); });
        return #ok(swapAmount);
    };

    public shared (msg) func approvePosition(spender : Principal, positionId : Nat) : async Result.Result<Bool, Types.Error> {
        _assertAccessible(msg.caller);
        _assertNotAnonymous(msg.caller);

        switch (_positionTickService.getUserPositionIds().get(PrincipalUtils.toAddress(msg.caller))) {
            case (?positionArray) {
                if (ListUtils.arrayContains(positionArray, positionId, Nat.equal)) {
                    _positionTickService.putAllowancedUserPosition(positionId, PrincipalUtils.toAddress(spender));
                    return #ok(true);
                } else {
                    return #err(#InternalError("Approve position failed: you don't own the position"));
                };
            };
            case (_) {
                return #err(#InternalError("Approve position failed: you don't have any positions"));
            };
        };
    };

    public shared (msg) func transferPosition(from : Principal, to : Principal, positionId : Nat) : async Result.Result<Bool, Types.Error> {
        _assertAccessible(msg.caller);
        _assertNotAnonymous(msg.caller);

        if (_hasActiveLimitOrder(positionId)) { return #err(#InternalError("Active limit order can not be transferred")); };
        var sender = PrincipalUtils.toAddress(msg.caller);
        var spender = _positionTickService.getAllowancedUserPosition(positionId);
        if ((not Text.equal(sender, spender)) and (not Principal.equal(msg.caller, from))) {
            return #err(#InternalError("Permission denied"));
        };
        if (_isBlacklisted(from)) { return #err(_blacklistedError(from)); };
        if (_isBlacklisted(to)) { return #err(_blacklistedError(to)); };

        var owner = PrincipalUtils.toAddress(from);
        switch (_positionTickService.getUserPositionIds().get(owner)) {
            case (?positionArray) {
                if (ListUtils.arrayContains(positionArray, positionId, Nat.equal)) {
                    let txIndex = _txState.startTransferPosition(msg.caller, _getCanisterId(), positionId, { owner = from; subaccount = null }, { owner = to; subaccount = null });

                    _positionTickService.deleteAllowancedUserPosition(positionId);
                    _positionTickService.removeUserPositionId(owner, positionId);
                    _positionTickService.putUserPositionId(PrincipalUtils.toAddress(to), positionId);

                    switch (_txState.getTransaction(txIndex)) {
                        case (null) { _log("[WARN][transferPosition] Transaction not found: txIndex=" # Nat.toText(txIndex)); };
                        case (?_tx) { try { _pushSwapInfoCache(_txState.transferPositionCompleted(txIndex)); } catch (e) { _log("[WARN][transferPosition] Push swap info cache failed: txIndex=" # Nat.toText(txIndex) # ", error=" # Error.message(e)); }; };
                    };
                    
                    // Update the user pool cache
                    ignore Timer.setTimer<system>(#nanoseconds (0), func() : async () { 
                        if (not _hasUserPosition(from)) { ignore await _positionIndexAct.updateUserPool(to, ?from); } 
                        else { ignore await _positionIndexAct.updateUserPool(to, null); }; 
                    });
                    // Active the jobs
                    ignore Timer.setTimer<system>(#seconds (3), func() : async () { _jobService.onActivity<system>(); });
                    return #ok(true);
                } else {
                    return #err(#InternalError("Transfer position failed: the sender doesn't own the position"));
                };
            };
            case (_) {
                return #err(#InternalError("Transfer position failed: the sender doesn't have any positions"));
            };
        };
    };

    private func _isQueuedWithdraw(txIndex : Nat) : Bool {
        switch (List.find<Types.WithdrawQueueItem>(_withdrawQueue, func(item : Types.WithdrawQueueItem) : Bool { item.txIndex == txIndex })) {
            case (?_) { true };
            case null { false };
        };
    };

    private func _pendingWithdrawError(txIndex : Nat) : ?Text {
        if (_isWithdrawInFlight(txIndex)) {
            return ?"Cannot refund: the withdraw transfer is still awaiting the ledger response. Wait for it to return before recovering.";
        };
        if (_isQueuedWithdraw(txIndex)) {
            return ?"Cannot refund: withdraw is still queued. Restart the withdraw queue so the original transfer can finish.";
        };
        if (_isHeldWithdraw(txIndex)) {
            return ?"Cannot refund: withdraw is held for a blacklisted principal. Remove it from the blacklist to release the original transfer.";
        };
        null
    };

    private func _adminRefundAggregateFor(relatedIndex : Nat) : { #done; #inProgress; #none } {
        var done = false;
        var inProgress = false;
        for ((_, tx) in _txState.getTransactions().vals()) {
            switch (tx.action) {
                case (#Refund(r)) {
                    if (r.relatedIndex == relatedIndex) {
                        switch (r.status) {
                            case (#Completed) { done := true };
                            case (#Created) { inProgress := true };
                            case (#CreditCompleted) { inProgress := true };
                            case (#Failed) {};
                        };
                    };
                };
                case (_) {};
            };
        };
        if (done) { #done } else if (inProgress) { #inProgress } else { #none };
    };

    public shared (msg) func deleteFailedTransaction(txId: Nat, refund : Bool) : async Result.Result<Bool, Types.Error> {
        _assertAccessible(msg.caller);
        _checkAdminPermission(msg.caller);
        switch (_txState.getTransaction(txId)) { 
            case (?transaction) {
                if (refund and _isBlacklisted(transaction.owner)) { return #err(_blacklistedError(transaction.owner)); };
                if(not refund) {
                    switch (_txState.getTransaction(txId)) {
                        case (null) { _log("[WARN][deleteFailedTransaction] Transaction not found: txId=" # Nat.toText(txId)); };
                        case (?_tx) { try { _pushSwapInfoCache(_txState.setFailed(txId, "Manually set as an exception")); } catch (e) { _log("[WARN][deleteFailedTransaction] Push swap info cache failed: txId=" # Nat.toText(txId) # ", error=" # Error.message(e)); }; };
                    };
                    return #ok(true);
                };
                switch (transaction.action) {
                    case (#Refund(i)) {
                        switch (i.status) {
                            case (#Completed) { return #ok(true) };
                            case (#Created) { return #err(#InternalError("Refund transaction still in progress")) };
                            case (#CreditCompleted) {
                                // Balance is already deducted and the transfer timer is gone. index == 0 means no ledger receipt was recorded.
                                // Wait 24h so an in-flight transfer cannot resolve after this retry.
                                if (i.transfer.index != 0) {
                                    let errMsg = "Cannot refund: refund transfer.index=" # Nat.toText(i.transfer.index) # " (already on ledger). Status=" # debug_show(i.status);
                                    _log("[ERROR][deleteFailedTransaction] Refund recovery rejected: txId=" # Nat.toText(txId) # ", " # errMsg);
                                    return #err(#InternalError(errMsg));
                                };
                                if (Int.abs(Time.now() - transaction.timestamp) < 24 * 60 * 60 * 1000000000) {
                                    let errMsg = "Refund still in flight (status=#CreditCompleted, age <24h); refusing refund to avoid double-pay if transfer resolves. Verify ledger directly or wait until age >=24h.";
                                    _log("[ERROR][deleteFailedTransaction] In-flight refund rejected: txId=" # Nat.toText(txId) # ", " # errMsg);
                                    return #err(#InternalError(errMsg));
                                };
                            };
                            case (#Failed) {
                                if (_isDuplicateRefund(i.err)) {
                                    let errMsg = "Cannot refund: the ledger reported this refund as a duplicate, so the funds already left the pool. Error=" # debug_show(i.err);
                                    _log("[ERROR][deleteFailedTransaction] Duplicate refund recovery rejected: txId=" # Nat.toText(txId) # ", " # errMsg);
                                    return #err(#InternalError(errMsg));
                                };
                            };
                        };
                    };
                    case (#Deposit(i)) {
                        if (i.status == #Completed) { return #err(#InternalError("Deposit already completed; refusing refund")); };
                        if (i.status == #Created and Int.abs(Time.now() - transaction.timestamp) < 24 * 60 * 60 * 1000000000) {
                            let errMsg = "Deposit still in flight (status=#Created, age <24h); refusing refund to avoid double-credit if transferFrom resolves. Verify ledger directly or wait until age >=24h.";
                            _log("[ERROR][deleteFailedTransaction] In-flight deposit refund rejected: txId=" # Nat.toText(txId) # ", " # errMsg);
                            return #err(#InternalError(errMsg));
                        };
                    };
                    case (#Withdraw(i)) {
                        if (i.status == #Completed) { return #err(#InternalError("Withdraw already completed; refusing refund")); };
                        switch (_pendingWithdrawError(txId)) {
                            case (?errMsg) {
                                _log("[ERROR][deleteFailedTransaction] Withdraw recovery rejected: txId=" # Nat.toText(txId) # ", " # errMsg);
                                return #err(#InternalError(errMsg));
                            };
                            case (null) {};
                        };
                        if (i.status == #Created and Int.abs(Time.now() - transaction.timestamp) < 24 * 60 * 60 * 1000000000) {
                            let errMsg = "Withdraw still in flight (status=#Created, age <24h); refusing refund to avoid double-pay if transfer resolves. Verify ledger directly or wait until age >=24h.";
                            _log("[ERROR][deleteFailedTransaction] In-flight withdraw refund rejected: txId=" # Nat.toText(txId) # ", " # errMsg);
                            return #err(#InternalError(errMsg));
                        };
                        if (i.status == #CreditCompleted) {
                            if (Int.abs(Time.now() - transaction.timestamp) < 24 * 60 * 60 * 1000000000) {
                                let errMsg = "Withdraw still in flight (status=#CreditCompleted, age <24h); refusing refund to avoid double-pay if transfer resolves. Verify ledger directly or wait until age >=24h.";
                                _log("[ERROR][deleteFailedTransaction] In-flight withdraw refund rejected: txId=" # Nat.toText(txId) # ", " # errMsg);
                                return #err(#InternalError(errMsg));
                            };
                        };
                    };
                    case (#OneStepSwap(i)) {
                        if (i.status == #Completed) { return #err(#InternalError("One-step swap already completed; refusing refund")); };
                        switch (_pendingWithdrawError(txId)) {
                            case (?errMsg) {
                                _log("[ERROR][deleteFailedTransaction] OneStepSwap withdraw recovery rejected: txId=" # Nat.toText(txId) # ", " # errMsg);
                                return #err(#InternalError(errMsg));
                            };
                            case (null) {};
                        };
                        if (i.status != #Failed and Int.abs(Time.now() - transaction.timestamp) < 24 * 60 * 60 * 1000000000) {
                            let errMsg = "One-step swap still in flight (status=" # debug_show(i.status) # ", age <24h); refusing refund to avoid draining pre-existing tokenHolder balance while the original deposit/swap may still complete. Verify ledger directly or wait until age >=24h.";
                            _log("[ERROR][deleteFailedTransaction] In-flight one-step swap refund rejected: txId=" # Nat.toText(txId) # ", " # errMsg);
                            return #err(#InternalError(errMsg));
                        };
                    };
                    case (_) {};
                };
                switch (_adminRefundAggregateFor(txId)) {
                    case (#done) { return #ok(true) };
                    case (#inProgress) { return #err(#InternalError("A refund for this transaction is already in progress")) };
                    case (#none) {};
                };
                switch (transaction.action) {
                    case (#Deposit(info)) {
                        let (token, tokenAct, tokenFee) = if (Principal.equal(info.transfer.token, Principal.fromText(_token0.address))) { (_token0, _token0Act, _token0Fee) } else { (_token1, _token1Act, _token1Fee) };
                        if (not _tokenHolderService.deposit(transaction.owner, token, info.transfer.amount)) {
                            let errMsg = "tokenHolder.deposit failed: owner=" # Principal.toText(transaction.owner) # ", token=" # token.address # ", amount=" # Nat.toText(info.transfer.amount);
                            _log("[ERROR][deleteFailedTransaction] Deposit re-credit failed: txId=" # Nat.toText(txId) # ", " # errMsg);
                            return #err(#InternalError(errMsg));
                        };
                        switch (await _refund<system>(token, tokenAct, transaction.owner, { owner = _getCanisterId(); subaccount = null }, { owner = transaction.owner; subaccount = null }, info.transfer.amount, tokenFee, ?PoolUtils.natToBlob(txId), txId)) {
                            case (#ok(_)) {};
                            case (#err(e)) {
                                _log("[ERROR][deleteFailedTransaction] Deposit refund failed: txId=" # Nat.toText(txId) # ", error=" # debug_show(e));
                                return #err(e);
                            };
                        };
                    };
                    case (#Withdraw(info)) {
                        if (info.transfer.index != 0) {
                            let errMsg = "Cannot refund: withdraw transfer.index=" # Nat.toText(info.transfer.index) # " (already on ledger). Status=" # debug_show(info.status);
                            _log("[ERROR][deleteFailedTransaction] Withdraw recovery rejected: txId=" # Nat.toText(txId) # ", " # errMsg);
                            return #err(#InternalError(errMsg));
                        };
                        let (token, tokenAct, tokenFee) = if (Principal.equal(info.transfer.token, Principal.fromText(_token0.address))) { (_token0, _token0Act, _token0Fee) } else { (_token1, _token1Act, _token1Fee) };
                        if (not _tokenHolderService.deposit(info.transfer.to.owner, token, info.transfer.amount)) {
                            let errMsg = "tokenHolder.deposit failed: to=" # Principal.toText(info.transfer.to.owner) # ", token=" # token.address # ", amount=" # Nat.toText(info.transfer.amount);
                            _log("[ERROR][deleteFailedTransaction] Withdraw re-credit failed: txId=" # Nat.toText(txId) # ", " # errMsg);
                            return #err(#InternalError(errMsg));
                        };
                        switch (await _refund<system>(token, tokenAct, transaction.owner, info.transfer.from, info.transfer.to, info.transfer.amount, tokenFee, ?PoolUtils.natToBlob(txId), txId)) {
                            case (#ok(_)) {};
                            case (#err(e)) {
                                _log("[ERROR][deleteFailedTransaction] Withdraw refund failed: txId=" # Nat.toText(txId) # ", error=" # debug_show(e));
                                return #err(e);
                            };
                        };
                    };
                    case (#Refund(info)) {
                        let (token, tokenAct, tokenFee) = if (Principal.equal(info.transfer.token, Principal.fromText(_token0.address))) { (_token0, _token0Act, _token0Fee) } else { (_token1, _token1Act, _token1Fee) };
                        if (not _tokenHolderService.deposit(info.transfer.to.owner, token, info.transfer.amount)) {
                            let errMsg = "tokenHolder.deposit failed: to=" # Principal.toText(info.transfer.to.owner) # ", token=" # token.address # ", amount=" # Nat.toText(info.transfer.amount);
                            _log("[ERROR][deleteFailedTransaction] Refund re-credit failed: txId=" # Nat.toText(txId) # ", " # errMsg);
                            return #err(#InternalError(errMsg));
                        };
                        // CreditCompleted retries point at this refund id, so a second call is stopped by _adminRefundAggregateFor.
                        // Failed retries keep the original business transaction as relatedIndex.
                        let retryRelatedIndex = if (info.status == #CreditCompleted) { txId } else { info.relatedIndex };
                        switch (await _refund<system>(token, tokenAct, transaction.owner, info.transfer.from, info.transfer.to, info.transfer.amount, tokenFee, ?PoolUtils.natToBlob(txId), retryRelatedIndex)) {
                            case (#ok(_)) {};
                            case (#err(e)) {
                                _log("[ERROR][deleteFailedTransaction] Refund retry failed: txId=" # Nat.toText(txId) # ", error=" # debug_show(e));
                                return #err(e);
                            };
                        };
                    };
                    case (#OneStepSwap(info)) {
                        if (info.swap.status != #Completed) {
                            let (token, tokenAct, tokenFee) = if (Principal.equal(info.deposit.transfer.token, Principal.fromText(_token0.address))) { (_token0, _token0Act, _token0Fee) } else { (_token1, _token1Act, _token1Fee) };
                            switch (await _refund<system>(token, tokenAct, transaction.owner, { owner = _getCanisterId(); subaccount = null }, { owner = transaction.owner; subaccount = null }, info.deposit.transfer.amount, tokenFee, ?PoolUtils.natToBlob(txId), txId)) {
                                case (#ok(_)) {};
                                case (#err(e)) {
                                    _log("[ERROR][deleteFailedTransaction] OneStepSwap deposit refund failed: txId=" # Nat.toText(txId) # ", error=" # debug_show(e));
                                    return #err(e);
                                };
                            };
                        }
                        else if (info.withdraw.status == #Failed or info.withdraw.status == #CreditCompleted) {
                            // #Failed: transfer was rejected. #CreditCompleted: balance was deducted but the queued transfer is gone.
                            // The outer guards already require 24h and that the withdraw is neither queued nor in flight.
                            if (info.withdraw.transfer.index != 0) {
                                let errMsg = "Cannot refund: withdraw transfer.index=" # Nat.toText(info.withdraw.transfer.index) # " (already on ledger). Status=" # debug_show(info.withdraw.status);
                                _log("[ERROR][deleteFailedTransaction] OneStepSwap withdraw recovery rejected: txId=" # Nat.toText(txId) # ", " # errMsg);
                                return #err(#InternalError(errMsg));
                            };
                            let (token, tokenAct, tokenFee) = if (Principal.equal(info.withdraw.transfer.token, Principal.fromText(_token0.address))) { (_token0, _token0Act, _token0Fee) } else { (_token1, _token1Act, _token1Fee) };
                            if (not _tokenHolderService.deposit(info.withdraw.transfer.to.owner, token, info.withdraw.transfer.amount)) {
                                let errMsg = "tokenHolder.deposit failed: to=" # Principal.toText(info.withdraw.transfer.to.owner) # ", token=" # token.address # ", amount=" # Nat.toText(info.withdraw.transfer.amount);
                                _log("[ERROR][deleteFailedTransaction] OneStepSwap withdraw re-credit failed: txId=" # Nat.toText(txId) # ", " # errMsg);
                                return #err(#InternalError(errMsg));
                            };
                            switch (await _refund<system>(token, tokenAct, transaction.owner, info.withdraw.transfer.from, info.withdraw.transfer.to, info.withdraw.transfer.amount, tokenFee, ?PoolUtils.natToBlob(txId), txId)) {
                                case (#ok(_)) {};
                                case (#err(e)) {
                                    _log("[ERROR][deleteFailedTransaction] OneStepSwap withdraw refund failed: txId=" # Nat.toText(txId) # ", error=" # debug_show(e));
                                    return #err(e);
                                };
                            };
                        }
                        else if (info.withdraw.status != #Completed) {
                            // #Created — tokenHolder has not been deducted, or the withdraw has not started.
                            let errMsg = "Cannot refund: withdraw status=" # debug_show(info.withdraw.status) # " (must be #Failed or #CreditCompleted with index 0 and age >=24h). Restart the withdraw queue or wait for natural completion.";
                            _log("[ERROR][deleteFailedTransaction] OneStepSwap withdraw recovery rejected: txId=" # Nat.toText(txId) # ", " # errMsg);
                            return #err(#InternalError(errMsg));
                        };
                    };
                    case (_) {
                        if (Int.abs(Time.now() - transaction.timestamp) < 24 * 60 * 60 * 1000000000) { return #err(#InternalError("Transaction is not expired")); };
                        try { _pushSwapInfoCache(txId); } catch (e) { _log("[WARN][deleteFailedTransaction] Push swap info cache failed: txId=" # Nat.toText(txId) # ", error=" # Error.message(e)); };
                    };  
                };
                return #ok(true);
            };
            case (_) { return #err(#InternalError("Transaction not found")); };
        };
    };

    public shared (msg) func upgradeTokenStandard(tokenCid: Principal) : async Result.Result<Text, Types.Error> {
        _assertAccessible(msg.caller);
        _checkControllerPermission(msg.caller);
        let address = Principal.toText(tokenCid);
        if ((not Text.equal(address, _token0.address)) and (not Text.equal(address, _token1.address))) {
            return #err(#InternalError("Wrong address"));
        };
        let token = if (Text.equal(address, _token0.address)) { _token0 } else { _token1 };
        if ((not Text.equal(token.standard, "ICRC1")) and ((not Text.equal(token.standard, "ICP")))) {
            return #err(#InternalError("Unsupported token standard"));
        };
        let act = actor(address) : actor {
            icrc1_supported_standards : shared query () -> async [{ url : Text; name : Text }];
        };
        let suppportedStandards: [{ url : Text; name : Text }] = await act.icrc1_supported_standards();
        var supported: Bool = false;
        label l for ( it in  suppportedStandards.vals() ) {
            if (Text.equal(it.name, "ICRC-2")) {
                supported := true;
                break l;
            }
        };
        if (supported) {
            if (Text.equal(address, _token0.address)) { 
                _token0 := { address = address; standard = "ICRC2" };
                _token0Act := TokenFactory.getAdapter(address, "ICRC2");
            } else {
                _token1 := { address = address; standard = "ICRC2" };
                _token1Act := TokenFactory.getAdapter(address, "ICRC2");
            };
            _tokenHolderService := TokenHolder.Service({
                token0 = _token0;
                token1 = _token1;
                balances = _tokenHolderService.getState().balances;
            });
            #ok("Success")
        } else {
            #err(#InternalError("This token does not support ICRC-2"))
        };
    };

    public shared (msg) func updateTokenFee() : async () {
        _checkAdminPermission(msg.caller);
        try { _token0Fee := await _token0Act.fee(); } catch (e) { _log("[WARN][updateTokenFee] Update token fee failed: error=" # Error.message(e)); };
        try { _token1Fee := await _token1Act.fee(); } catch (e) { _log("[WARN][updateTokenFee] Update token fee failed: error=" # Error.message(e)); };
    };

    public query (msg) func quote(args : Types.SwapArgs) : async Result.Result<Nat, Types.Error> {
        if (not _isTradingAllowed(msg.caller)) { return #err(_withdrawOnlyError()); };
        return _preSwap(args, msg.caller);
    };

    public query (msg) func quoteForAll(args : Types.SwapArgs) : async Result.Result<Nat, Types.Error> {
        if (not _isTradingAllowed(msg.caller)) { return #err(_withdrawOnlyError()); };
        return _preSwapForAll(args, msg.caller);
    };

    public query func refreshIncome(positionId : Nat) : async Result.Result<{ tokensOwed0 : Nat; tokensOwed1 : Nat }, Types.Error> {
        if (not _userPositionExists(positionId)) { return #err(_positionClosedError(positionId)); };
        let result = switch (_refreshIncome(positionId)) {
            case (#ok(result)) { result };
            case (#err(code)) { throw Error.reject(code) };
        };
        return #ok({
            tokensOwed0 = result.tokensOwed0;
            tokensOwed1 = result.tokensOwed1;
        });
    };

    public query func batchRefreshIncome(positionIds : [Nat]) : async Result.Result<{ totalTokensOwed0 : Nat; totalTokensOwed1 : Nat; tokenIncome : [(Nat, { tokensOwed0 : Nat; tokensOwed1 : Nat })] }, Types.Error> {
        var totalTokensOwed0 : Nat = 0;
        var totalTokensOwed1 : Nat = 0;
        var tokenIncomeBuffer : Buffer.Buffer<(Nat, { tokensOwed0 : Nat; tokensOwed1 : Nat })> = Buffer.Buffer<(Nat, { tokensOwed0 : Nat; tokensOwed1 : Nat })>(0);
        for (positionId in positionIds.vals()) {
            var userPosition = _positionTickService.getUserPosition(positionId);
            let result = if (Nat.equal(userPosition.liquidity, 0)) {
                { tokensOwed0 = 0; tokensOwed1 = 0 };
            } else {
                switch (_refreshIncome(positionId)) {
                    case (#ok(result)) { result };
                    case (#err(_)) { { tokensOwed0 = 0; tokensOwed1 = 0 } };
                };
            };
            totalTokensOwed0 := totalTokensOwed0 + result.tokensOwed0;
            totalTokensOwed1 := totalTokensOwed1 + result.tokensOwed1;
            tokenIncomeBuffer.add((positionId, { tokensOwed0 = result.tokensOwed0; tokensOwed1 = result.tokensOwed1 }));
        };
        return #ok({
            totalTokensOwed0 = totalTokensOwed0;
            totalTokensOwed1 = totalTokensOwed1;
            tokenIncome = Buffer.toArray(tokenIncomeBuffer);
        });
    };

    public query func getCachedTokenFee() : async { token0Fee : Nat; token1Fee : Nat; } {
        return {
            token0Fee = _token0Fee;
            token1Fee = _token1Fee;
        };
    };

    public shared (msg) func getTokenBalance() : async { token0 : Nat; token1 : Nat; } {
        _assertAccessible(msg.caller);
        _checkAdminPermission(msg.caller);
        var canisterId = Principal.fromActor(this);
        return {
            token0 = await _token0Act.balanceOf({ owner = canisterId; subaccount = null; });
            token1 = await _token1Act.balanceOf({ owner = canisterId; subaccount = null; });
        };
    };

    public query func getTickInfos(offset : Nat, limit : Nat) : async Result.Result<Types.Page<Types.TickLiquidityInfo>, Types.Error> {
        var tempTickList = List.nil<(Text, Types.TickInfo)>();
        var begin : Nat = 0;
        label l {
            for ((tickIndex, tickInfo) in _positionTickService.getTicks().entries()) {
                if (begin >= offset and begin < (offset + limit)) {
                    tempTickList := List.push((tickIndex, tickInfo), tempTickList);
                };
                if (begin >= (offset + limit)) { break l };
                begin := begin + 1;
            };
        };

        var tickLiquidityInfoList : Buffer.Buffer<Types.TickLiquidityInfo> = Buffer.Buffer<Types.TickLiquidityInfo>(0);
        for ((tickIndex, tickInfo) in List.toArray(tempTickList).vals()) {
            var sqrtRatioX = switch (TickMath.getSqrtRatioAtTick(SafeInt.Int24(TextUtils.toInt(tickIndex)))) {
                case (#ok(r)) { r };
                case (#err(code)) { throw Error.reject(code) };
            };
            var tempInfo = {
                liquidityGross = tickInfo.liquidityGross;
                liquidityNet = tickInfo.liquidityNet;
                price0 = sqrtRatioX;
                price1 = 1 / sqrtRatioX;
                tickIndex : Int = TextUtils.toInt(tickIndex);
                price0Decimal = 1;
                price1Decimal = 1;
            };
            tickLiquidityInfoList.add(tempInfo);
        };
        return #ok({
            totalElements = _positionTickService.getTicks().size();
            content = Buffer.toArray(tickLiquidityInfoList);
            offset = offset;
            limit = limit;
        });
    };

    public query func sumTick() : async Result.Result<Int, Types.Error> {
        var sum : Int = 0;
        for ((tickIndex, tickInfo) in _positionTickService.getTicks().entries()) {
            sum += tickInfo.liquidityNet;
        };
        return #ok(sum);
    };

    public query func getUserPositionWithTokenAmount(offset : Nat, limit : Nat) : async Result.Result<Types.Page<Types.UserPositionInfoWithTokenAmount>, Types.Error> {
        var tempUserPositionList = List.nil<(Nat, Types.UserPositionInfo)>();
        var begin : Nat = 0;
        label l {
            for ((positionId, userPositionInfo) in _positionTickService.getUserPositions().entries()) {
                if (begin >= offset and begin < (offset + limit)) {
                    tempUserPositionList := List.push((positionId, userPositionInfo), tempUserPositionList);
                };
                if (begin >= (offset + limit)) { break l };
                begin := begin + 1;
            };
        };
        let resultArr : Buffer.Buffer<Types.UserPositionInfoWithTokenAmount> = Buffer.Buffer<Types.UserPositionInfoWithTokenAmount>(0);
        for ((positionId, userPositionInfo) in List.toArray<(Nat, Types.UserPositionInfo)>(tempUserPositionList).vals()) {
            var sqrtRatioAX96 = switch (TickMath.getSqrtRatioAtTick(SafeInt.Int24(userPositionInfo.tickLower))) {
                case (#ok(r)) { r };
                case (#err(code)) {
                    throw Error.reject("TickMath getSqrtRatio A AtTick " # debug_show (code));
                };
            };
            var sqrtRatioBX96 = switch (TickMath.getSqrtRatioAtTick(SafeInt.Int24(userPositionInfo.tickUpper))) {
                case (#ok(r)) { r };
                case (#err(code)) {
                    throw Error.reject("TickMath getSqrtRatio B AtTick " # debug_show (code));
                };
            };
            var result = LiquidityAmounts.getAmountsForLiquidity(
                SafeUint.Uint160(_sqrtPriceX96),
                SafeUint.Uint160(sqrtRatioAX96),
                SafeUint.Uint160(sqrtRatioBX96),
                SafeUint.Uint128(userPositionInfo.liquidity),
            );
            ignore switch (
                _positionTickService.modifyPosition(
                    _tick,
                    _sqrtPriceX96,
                    _liquidity,
                    _feeGrowthGlobal0X128,
                    _feeGrowthGlobal1X128,
                    _maxLiquidityPerTick,
                    _tickSpacing,
                    userPositionInfo.tickLower,
                    userPositionInfo.tickUpper,
                    0,
                )
            ) {
                case (#ok(result)) { result };
                case (#err(_)) { throw Error.reject("Refresh income failed"); };
            };
            let positionKey = "" # Int.toText(userPositionInfo.tickLower) # "_" # Int.toText(userPositionInfo.tickUpper) # "";
            var positionInfo = _positionTickService.getPosition(positionKey);
            let distributedFeeResult = _distributeFee(positionInfo, userPositionInfo);
            resultArr.add({
                id = positionId;
                tickLower = userPositionInfo.tickLower;
                tickUpper = userPositionInfo.tickUpper;
                liquidity = userPositionInfo.liquidity;
                feeGrowthInside0LastX128 = userPositionInfo.feeGrowthInside0LastX128;
                feeGrowthInside1LastX128 = userPositionInfo.feeGrowthInside1LastX128;
                token0Amount = result.amount0;
                token1Amount = result.amount1;
                tokensOwed0 = SafeUint.Uint128(userPositionInfo.tokensOwed0).add(SafeUint.Uint128(distributedFeeResult.swapFee0Lp)).val();
                tokensOwed1 = SafeUint.Uint128(userPositionInfo.tokensOwed1).add(SafeUint.Uint128(distributedFeeResult.swapFee1Lp)).val();
            });
        };
        return #ok({
            totalElements = _positionTickService.getUserPositions().size();
            content = Buffer.toArray(resultArr);
            offset = offset;
            limit = limit;
        });
    };

    public query func getUserByPositionId(positionId : Nat) : async Result.Result<Text, Types.Error> {
        var userAccount = "";
        label l {
            for ((user, positionIds) in _positionTickService.getUserPositionIds().entries()) {
                if (CollectionUtils.arrayContains(positionIds, positionId, Nat.equal)) {
                    userAccount := user;
                    break l;
                };
            };
        };
        return #ok(userAccount);
    };

    public query func getUserPositionIdsByPrincipal(owner : Principal) : async Result.Result<[Nat], Types.Error> {
        let positionIds = _positionTickService.getUserPositionIdsByOwner(PrincipalUtils.toAddress(owner));
        return #ok(positionIds);
    };

    public query func getUserPositionsByPrincipal(owner : Principal) : async Result.Result<[Types.UserPositionInfoWithId], Types.Error> {
        let resultArr : Buffer.Buffer<Types.UserPositionInfoWithId> = Buffer.Buffer<Types.UserPositionInfoWithId>(0);
        let positionIds = _positionTickService.getUserPositionIdsByOwner(PrincipalUtils.toAddress(owner));
        for (positionId in positionIds.vals()) {
            var userPositionInfo = _positionTickService.getUserPosition(positionId);
            resultArr.add({
                id = positionId;
                tickLower = userPositionInfo.tickLower;
                tickUpper = userPositionInfo.tickUpper;
                liquidity = userPositionInfo.liquidity;
                feeGrowthInside0LastX128 = userPositionInfo.feeGrowthInside0LastX128;
                feeGrowthInside1LastX128 = userPositionInfo.feeGrowthInside1LastX128;
                tokensOwed0 = userPositionInfo.tokensOwed0;
                tokensOwed1 = userPositionInfo.tokensOwed1;
            });
        };
        return #ok(Buffer.toArray(resultArr));
    };

    public query func getUserPositions(offset : Nat, limit : Nat) : async Result.Result<Types.Page<Types.UserPositionInfoWithId>, Types.Error> {
        let resultArr : Buffer.Buffer<Types.UserPositionInfoWithId> = Buffer.Buffer<Types.UserPositionInfoWithId>(0);
        var begin : Nat = 0;
        label l {
            for ((positionId, userPositionInfo) in _positionTickService.getUserPositions().entries()) {
                if (begin >= offset and begin < (offset + limit)) {
                    resultArr.add({
                        id = positionId;
                        tickLower = userPositionInfo.tickLower;
                        tickUpper = userPositionInfo.tickUpper;
                        liquidity = userPositionInfo.liquidity;
                        feeGrowthInside0LastX128 = userPositionInfo.feeGrowthInside0LastX128;
                        feeGrowthInside1LastX128 = userPositionInfo.feeGrowthInside1LastX128;
                        tokensOwed0 = userPositionInfo.tokensOwed0;
                        tokensOwed1 = userPositionInfo.tokensOwed1;
                    });
                };
                if (begin >= (offset + limit)) { break l };
                begin := begin + 1;
            };
        };
        return #ok({
            totalElements = _positionTickService.getUserPositions().size();
            content = Buffer.toArray(resultArr);
            offset = offset;
            limit = limit;
        });
    };

    public query func getPositions(offset : Nat, limit : Nat) : async Result.Result<Types.Page<Types.PositionInfoWithId>, Types.Error> {
        let resultArr : Buffer.Buffer<Types.PositionInfoWithId> = Buffer.Buffer<Types.PositionInfoWithId>(0);
        var begin : Nat = 0;
        label l {
            for ((positionId, positionInfo) in _positionTickService.getPositions().entries()) {
                if (begin >= offset and begin < (offset + limit)) {
                    resultArr.add({
                        id = positionId;
                        liquidity = positionInfo.liquidity;
                        feeGrowthInside0LastX128 = positionInfo.feeGrowthInside0LastX128;
                        feeGrowthInside1LastX128 = positionInfo.feeGrowthInside1LastX128;
                        tokensOwed0 = positionInfo.tokensOwed0;
                        tokensOwed1 = positionInfo.tokensOwed1;
                    });
                };
                if (begin >= (offset + limit)) { break l };
                begin := begin + 1;
            };
        };
        return #ok({
            totalElements = _positionTickService.getPositions().size();
            content = Buffer.toArray(resultArr);
            offset = offset;
            limit = limit;
        });
    };

    public query func getTicks(offset : Nat, limit : Nat) : async Result.Result<Types.Page<Types.TickInfoWithId>, Types.Error> {
        let resultArr : Buffer.Buffer<Types.TickInfoWithId> = Buffer.Buffer<Types.TickInfoWithId>(0);
        var begin : Nat = 0;
        label l {
            for ((tickId, tickInfo) in _positionTickService.getTicks().entries()) {
                if (begin >= offset and begin < (offset + limit)) {
                    resultArr.add({
                        id = tickId;
                        liquidityGross = tickInfo.liquidityGross;
                        liquidityNet = tickInfo.liquidityNet;
                        feeGrowthOutside0X128 = tickInfo.feeGrowthOutside0X128;
                        feeGrowthOutside1X128 = tickInfo.feeGrowthOutside1X128;
                        tickCumulativeOutside = tickInfo.tickCumulativeOutside;
                        secondsPerLiquidityOutsideX128 = tickInfo.secondsPerLiquidityOutsideX128;
                        secondsOutside = tickInfo.secondsOutside;
                        initialized = tickInfo.initialized;
                    });
                };
                if (begin >= (offset + limit)) { break l };
                begin := begin + 1;
            };
        };
        return #ok({
            totalElements = _positionTickService.getTicks().size();
            content = Buffer.toArray(resultArr);
            offset = offset;
            limit = limit;
        });
    };

    public query func getTickBitmaps() : async Result.Result<[(Int, Nat)], Types.Error> {
        return #ok(Iter.toArray(_positionTickService.getTickBitmaps().entries()));
    };

    public query func getFeeGrowthGlobal() : async Result.Result<{ feeGrowthGlobal0X128 : Nat; feeGrowthGlobal1X128 : Nat; }, Types.Error> {
        return #ok({
            feeGrowthGlobal0X128 = _feeGrowthGlobal0X128;
            feeGrowthGlobal1X128 = _feeGrowthGlobal1X128;
        });
    };

    public query func getUserPositionIds() : async Result.Result<[(Text, [Nat])], Types.Error> {
        return #ok(Iter.toArray(_positionTickService.getUserPositionIds().entries()));
    };

    public query func metadata() : async Result.Result<Types.PoolMetadata, Types.Error> {
        var metadata = {
            key = PoolUtils.getPoolKey(_token0, _token1, _fee);
            token0 = _token0;
            token1 = _token1;
            fee = _fee;
            tick = _tick;
            liquidity = _liquidity;
            sqrtPriceX96 = _sqrtPriceX96;
            maxLiquidityPerTick = _maxLiquidityPerTick;
            nextPositionId = _nextPositionId;
        };
        #ok(metadata);
    };

    // Fully decreased positions are removed from storage, so an unknown id is reported as closed rather than
    // falling through to _refreshIncome with zeroed ticks ("illegal ticks").
    private func _userPositionExists(positionId : Nat) : Bool {
        Option.isSome(_positionTickService.getUserPositions().get(positionId))
    };
    private func _positionClosedError(positionId : Nat) : Types.Error {
        #InternalError("Position " # Nat.toText(positionId) # " is closed or does not exist")
    };

    public query func getUserPosition(positionId : Nat) : async Result.Result<Types.UserPositionInfo, Types.Error> {
        if (not _userPositionExists(positionId)) { return #err(_positionClosedError(positionId)); };
        let refreshResult = switch (_refreshIncome(positionId)) {
            case (#ok(result)) { result };
            case (#err(code)) { throw Error.reject(code) };
        };
        let userPositionInfo = _positionTickService.getUserPosition(positionId);
        return #ok({
            tickLower = userPositionInfo.tickLower;
            tickUpper = userPositionInfo.tickUpper;
            liquidity = userPositionInfo.liquidity;
            feeGrowthInside0LastX128 = userPositionInfo.feeGrowthInside0LastX128;
            feeGrowthInside1LastX128 = userPositionInfo.feeGrowthInside1LastX128;
            tokensOwed0 = refreshResult.tokensOwed0;
            tokensOwed1 = refreshResult.tokensOwed1;
        });
    };
    
    public query func getUserUnusedBalance(account : Principal) : async Result.Result<{ balance0 : Nat; balance1 : Nat }, Types.Error> {
        return #ok(_tokenHolderService.getBalances(account));
    };

    public query func getPosition(args : Types.GetPositionArgs) : async Result.Result<Types.PositionInfo, Types.Error> {
        return #ok(_positionTickService.getPosition("" # Int.toText(args.tickLower) # "_" # Int.toText(args.tickUpper) # ""));
    };

    public query func getTokenAmountState() : async Result.Result<{ token0Amount : Nat; token1Amount : Nat; swapFee0Repurchase : Nat; swapFee1Repurchase : Nat; swapFeeReceiver : Text;}, Types.Error> {
        return #ok({
            token0Amount = _tokenAmountService.getTokenAmount0();
            token1Amount = _tokenAmountService.getTokenAmount1();
            swapFee0Repurchase = _tokenAmountService.getSwapFee0Repurchase();
            swapFee1Repurchase = _tokenAmountService.getSwapFee1Repurchase();
            swapFeeReceiver = Principal.toText(feeReceiverCid);
        });
    };

    public query (msg) func getSwapRecordState() : async Result.Result<{
        records : [Types.SwapRecordInfo];
        retryCount : Nat;
        errors : [Types.PushError];
    }, Types.Error> {
        _checkAdminPermission(msg.caller);
        var swapRecordState = _swapRecordService.getState();
        return #ok({
            records = swapRecordState.records;
            retryCount = swapRecordState.retryCount;
            errors = swapRecordState.errors;
        });
    };

    public query (msg) func getPendingSyncData(limit : ?Nat) : async [Types.SwapRecordInfo] {
        _checkAdminPermission(msg.caller);
        _swapRecordService.getPendingSyncData(limit);
    };

    public shared({caller}) func deleteSyncedData(ids : [Nat]) : async () {
        _checkAdminPermission(caller);
        _swapRecordService.deleteSyncedData(ids);
    };

    public query func getInitArgs() : async Result.Result<Types.PoolInitArgs, Types.Error> {
        return #ok({
            token0 = token0;
            token1 = token1;
            feeReceiverCid = feeReceiverCid;
            trustedCanisterManagerCid = trustedCanisterManagerCid;
            positionIndexCid = positionIndexCid;
        });
    };

    public query func checkOwnerOfUserPosition(owner : Principal, positionId : Nat) : async Result.Result<Bool, Types.Error> {
        return #ok(_positionTickService.checkUserPositionIdByOwner(PrincipalUtils.toAddress(owner), positionId));
    };

    public query (msg) func allTokenBalance(offset : Nat, limit : Nat) : async Result.Result<Types.Page<(Principal, TokenHolder.AccountBalance)>, Types.Error> {
        _log("[INFO][allTokenBalance] Request received: caller=" # debug_show(msg.caller) # ", timestamp=" # debug_show(Time.now()));
        let resultArr : Buffer.Buffer<(Principal, TokenHolder.AccountBalance)> = Buffer.Buffer<(Principal, TokenHolder.AccountBalance)>(0);
        var begin : Nat = 0;
        label l {
            for ((principal, balance) in _tokenHolderService.getAllBalances().entries()) {
                if (begin >= offset and begin < (offset + limit)) {
                    resultArr.add((principal, balance));
                };
                if (begin >= (offset + limit)) { break l };
                begin := begin + 1;
            };
        };
        return #ok({
            totalElements = _tokenHolderService.getAllBalances().size();
            content = Buffer.toArray(resultArr);
            offset = offset;
            limit = limit;
        });
    };

    // public query func getTransactionsByOwner(owner : Principal) : async Result.Result<[(Nat, Tx.Transaction)], Types.Error> {
    //     var transactions : Buffer.Buffer<(Nat, Tx.Transaction)> = Buffer.Buffer<(Nat, Tx.Transaction)>(0);
    //     for ((txId, tx) in _txState.getTransactions().vals()) {
    //         if (Principal.equal(tx.owner, owner)) {
    //             transactions.add((txId, tx));
    //         };
    //     };
    //     return #ok(Buffer.toArray(transactions));
    // };

    public query func getFailedTransactions() : async Result.Result<[(Nat, Tx.Transaction)], Types.Error> {
        var failedTransactions : Buffer.Buffer<(Nat, Tx.Transaction)> = Buffer.Buffer<(Nat, Tx.Transaction)>(0);
        for ((txId, tx) in _txState.getTransactions().vals()) {
            switch (tx.action) {
                case (#Deposit(info)) { if (info.status == #Failed) { failedTransactions.add((txId, tx)); }; };
                case (#Withdraw(info)) { if (info.status == #Failed) { failedTransactions.add((txId, tx)); }; };
                case (#Refund(info)) { if (info.status == #Failed) { failedTransactions.add((txId, tx)); }; };
                case (#AddLiquidity(info)) { if (info.status == #Failed) { failedTransactions.add((txId, tx)); }; };
                case (#DecreaseLiquidity(info)) { if (info.status == #Failed) { failedTransactions.add((txId, tx)); }; };
                case (#Claim(info)) { if (info.status == #Failed) { failedTransactions.add((txId, tx)); }; };
                case (#Swap(info)) { if (info.status == #Failed) { failedTransactions.add((txId, tx)); }; };
                case (#TransferPosition(info)) { if (info.status == #Failed) { failedTransactions.add((txId, tx)); }; };
                case (#AddLimitOrder(info)) { if (info.status == #Failed) { failedTransactions.add((txId, tx)); }; };
                case (#RemoveLimitOrder(info)) { if (info.status == #Failed) { failedTransactions.add((txId, tx)); }; };
                case (#ExecuteLimitOrder(info)) { if (info.status == #Failed) { failedTransactions.add((txId, tx)); }; };
                case (#OneStepSwap(info)) {
                    if (info.status == #Failed or info.deposit.status == #Failed or info.swap.status == #Failed or info.withdraw.status == #Failed) { failedTransactions.add((txId, tx)); };
                };
            };
        };
        return #ok(Buffer.toArray(failedTransactions));
    };

    public query (msg) func getTransactions() : async Result.Result<[(Nat, Tx.Transaction)], Types.Error> {
        _checkAdminPermission(msg.caller);
        return #ok(_txState.getTransactions());
    };

    public shared func getCycleInfo() : async Result.Result<Types.CycleInfo, Types.Error> {
        return #ok({
            balance = Cycles.balance();
            available = Cycles.available();
        });
    };

    // --------------------------- ACL ------------------------------------
    public shared (msg) func setAdmins(admins : [Principal]) : async () {
        _assertAccessible(msg.caller);
        _checkControllerPermission(msg.caller);
        // Empty array is allowed: explicit reset to "no admins" (controller fallback still applies).
        for (i in admins.keys()) {
            let admin = admins[i];
            if (Principal.isAnonymous(admin)) { throw Error.reject("Anonymous principals cannot be pool admins"); };
            for (j in admins.keys()) {
                if (j > i and Principal.equal(admins[j], admin)) { throw Error.reject("Duplicate admin principal: " # Principal.toText(admin)); };
            };
        };
        _admins := admins;
    };
    public query func getAdmins(): async [Principal] {
        return _admins;
    };
    
    public shared (msg) func setAvailable(available : Bool) : async () {
        _assertAccessible(msg.caller);
        _checkAdminPermission(msg.caller);
        _available := available;
    };
    public shared (msg) func setWhiteList(whiteList: [Principal]): async () {
        _assertAccessible(msg.caller);
        _checkAdminPermission(msg.caller);
        _whiteList := whiteList;
    };
    public query func getAvailabilityState() : async {
        available : Bool;
        whiteList : [Principal];
    } {
        return {
            available = _available;
            whiteList = _whiteList;
        };
    };
    public shared (msg) func setMode(mode : Types.PoolMode) : async () {
        _assertAccessible(msg.caller);
        _checkAdminPermission(msg.caller);
        _mode := mode;
    };
    public query func getMode() : async Types.PoolMode { _mode };
    // Applies remove before add, so a principal listed in both ends up blacklisted.
    public shared (msg) func setBlacklist(add : [Principal], remove : [Principal]) : async Result.Result<[Principal], Types.Error> {
        _assertAccessible(msg.caller);
        _checkAdminPermission(msg.caller);
        for (p in add.vals()) {
            if (Prim.isController(p)) { return #err(#InternalError("Controller cannot be blacklisted: " # Principal.toText(p))); };
            if (CollectionUtils.arrayContains<Principal>(_admins, p, Principal.equal)) { return #err(#InternalError("Admin cannot be blacklisted: " # Principal.toText(p))); };
        };
        let next = Buffer.fromArray<Principal>(Array.filter<Principal>(_blacklist, func(p : Principal) : Bool {
            not CollectionUtils.arrayContains<Principal>(remove, p, Principal.equal)
        }));
        for (p in add.vals()) {
            if (not Buffer.contains<Principal>(next, p, Principal.equal)) { next.add(p); };
        };
        _blacklist := Buffer.toArray(next);
        if (remove.size() > 0) {
            _releaseHeldWithdraws<system>();
            ignore Timer.setTimer<system>(#nanoseconds (0), _checkLimitOrder);
        };
        _log("[INFO][setBlacklist] caller=" # Principal.toText(msg.caller) # ", add=" # debug_show(add) # ", remove=" # debug_show(remove));
        #ok(_blacklist)
    };
    public query func getBlacklist() : async [Principal] { _blacklist };
    public query func getHeldWithdraws() : async [Types.WithdrawQueueItem] { List.toArray(_heldWithdraws) };
    private func _isPrivileged(caller: Principal) : Bool {
        CollectionUtils.arrayContains<Principal>(_whiteList, caller, Principal.equal)
            or CollectionUtils.arrayContains<Principal>(_admins, caller, Principal.equal)
            or Prim.isController(caller)
    };
    // Note: Controllers and admins bypass the _available flag. This is by design —
    // controllers need access during upgrades/maintenance when the pool is paused.
    private func _isAvailable(caller: Principal) : Bool { _available or _isPrivileged(caller) };
    // Opening/adding positions and swapping. Privileged callers bypass #WithdrawOnly, as they bypass _available.
    private func _isTradingAllowed(caller: Principal) : Bool {
        switch (_mode) {
            case (#Normal) { true };
            case (#WithdrawOnly) { _isPrivileged(caller) };
        };
    };
    private func _withdrawOnlyError() : Types.Error { #InternalError("Pool is in withdraw-only mode") };
    private func _isBlacklisted(p : Principal) : Bool {
        (not Prim.isController(p))
            and (not CollectionUtils.arrayContains<Principal>(_admins, p, Principal.equal))
            and CollectionUtils.arrayContains<Principal>(_blacklist, p, Principal.equal)
    };
    private func _blacklistedError(p : Principal) : Types.Error { #InternalError("Principal is blacklisted: " # Principal.toText(p)) };
    private func _checkControllerPermission(caller: Principal) {
        assert(Prim.isController(caller));
    };
    private func _checkAdminPermission(caller: Principal) {
        assert(not Principal.isAnonymous(caller));
        assert(CollectionUtils.arrayContains<Principal>(_admins, caller, Principal.equal) or Prim.isController(caller));
    };
    private func _hasPermission(msg: Types.SwapPoolMsg, caller: Principal): Bool {
        switch (msg) {
            // Controller
            case (#init _)                   { (not _inited) and Prim.isController(caller) };
            case (#setAdmins _)              { Prim.isController(caller) };
            case (#upgradeTokenStandard _)   { Prim.isController(caller) };
            // Admin
            case (#getDebugLog _)            { CollectionUtils.arrayContains<Principal>(_admins, caller, Principal.equal) or Prim.isController(caller) };
            case (#deleteSyncedData _)       { CollectionUtils.arrayContains<Principal>(_admins, caller, Principal.equal) or Prim.isController(caller) };
            case (#depositAllAndMint _)      { CollectionUtils.arrayContains<Principal>(_admins, caller, Principal.equal) or Prim.isController(caller) };
            case (#setAvailable _)           { CollectionUtils.arrayContains<Principal>(_admins, caller, Principal.equal) or Prim.isController(caller) };
            case (#setMode _)                { CollectionUtils.arrayContains<Principal>(_admins, caller, Principal.equal) or Prim.isController(caller) };
            case (#setBlacklist _)           { CollectionUtils.arrayContains<Principal>(_admins, caller, Principal.equal) or Prim.isController(caller) };
            case (#setWhiteList _)           { CollectionUtils.arrayContains<Principal>(_admins, caller, Principal.equal) or Prim.isController(caller) };
            case (#getTokenBalance _)        { CollectionUtils.arrayContains<Principal>(_admins, caller, Principal.equal) or Prim.isController(caller) };
            // Anyone
            case (_)                            { true };
        }
    };

    // --------------------------- Version Control ------------------------------------
    private var _version : Text = "3.7.10";
    public query func getVersion() : async Text { _version };
    // --------------------------- mistransfer recovery ------------------------------------
    private let _MISTRANSFER_WINDOW_NS : Int = 60_000_000_000;
    private let _MISTRANSFER_MAX_CALLS_PER_WINDOW : Nat = 10;
    private let _MISTRANSFER_PRUNE_SIZE : Nat = 1000;
    private var _mistransferCalls = HashMap.HashMap<Principal, (Int, Nat)>(0, Principal.equal, Principal.hash);
    // Must be called before the first await so the count is committed even if a later call traps.
    private func _takeMistransferQuota(caller : Principal) : Bool {
        let now = Time.now();
        let (windowStart, count) = switch (_mistransferCalls.get(caller)) {
            case (?(start, n)) { if (now - start < _MISTRANSFER_WINDOW_NS) { (start, n) } else { (now, 0) } };
            case (null) { (now, 0) };
        };
        if (count >= _MISTRANSFER_MAX_CALLS_PER_WINDOW) { return false; };
        if (_mistransferCalls.size() >= _MISTRANSFER_PRUNE_SIZE) {
            for ((principal, (start, _)) in Iter.toArray(_mistransferCalls.entries()).vals()) {
                if (now - start >= _MISTRANSFER_WINDOW_NS) { _mistransferCalls.delete(principal); };
            };
        };
        _mistransferCalls.put(caller, (windowStart, count + 1));
        return true;
    };
    public shared({caller}) func getMistransferBalance(token: Types.Token) : async Result.Result<Nat, Types.Error> {
        _assertAccessible(caller);
        if (Text.equal(token.address, _token0.address) or Text.equal(token.address, _token1.address)) return #err(#InternalError("Use deposit and withdraw instead"));
        if (not Text.equal(token.standard, "ICRC1")) return #err(#InternalError("Only ICRC-1 standard is supported"));
        if (not _takeMistransferQuota(caller)) return #err(#InternalError("Too many mistransfer requests, please try again later"));
        if(not (await _trustAct.isCanisterTrusted(Principal.fromText(token.address)))) {
            return #err(#InternalError("Untrusted canister: " # token.address));
        };
        let act : TokenAdapterTypes.TokenAdapter = TokenFactory.getAdapter(token.address, token.standard);
        return #ok(await act.balanceOf({ owner = Principal.fromActor(this); subaccount = Option.make(AccountUtils.principalToBlob(caller)); }))
    };
    public shared({caller}) func withdrawMistransferBalance(token: Types.Token) : async Result.Result<Nat, Types.Error> {
        _assertAccessible(caller);
        _assertNotAnonymous(caller);
        if (not _isTradingAllowed(caller)) { return #err(_withdrawOnlyError()); };
        
        if (Text.equal(token.address, _token0.address) or Text.equal(token.address, _token1.address)) return #err(#InternalError("Use deposit and withdraw instead"));
        if (not Text.equal(token.standard, "ICRC1")) return #err(#InternalError("Only ICRC-1 standard is supported"));
        if (not _takeMistransferQuota(caller)) return #err(#InternalError("Too many mistransfer requests, please try again later"));
        // validate if the canister is trusted.
        if(not (await _trustAct.isCanisterTrusted(Principal.fromText(token.address)))) {
            return #err(#InternalError("Untrusted canister: " # token.address));
        };
        let tokenAct : TokenAdapterTypes.TokenAdapter = TokenFactory.getAdapter(token.address, token.standard);
        let balance : Nat = await tokenAct.balanceOf({ owner = Principal.fromActor(this); subaccount = Option.make(AccountUtils.principalToBlob(caller)); });
        let fee: Nat = await tokenAct.fee();
        if (balance > fee) {
            let amount = Nat.sub(balance, fee);
            let fromSubaccount: ?Blob = Option.make(AccountUtils.principalToBlob(caller));
            switch (await tokenAct.transfer({ 
                from = { owner = Principal.fromActor(this); subaccount = fromSubaccount }; 
                from_subaccount = fromSubaccount; 
                to = { owner = caller; subaccount = null }; 
                amount = amount; 
                fee = Option.make(fee); 
                memo = null; 
                created_at_time = null 
            })){
                case (#Ok(index)) {
                    return #ok(index);
                };
                case (#Err(msg)) {
                    return #err(#InternalError("Transfer failed: " # debug_show(msg)));
                };
            }
        } else {
            return #err(#InternalError("Insufficient balance: " # Nat.toText(balance)));
        };
    };

    // --------------------------- ICRC28 ------------------------------------
    private stable var _icrc28_trusted_origins : [Text] = [
        "https://standards.identitykit.xyz",
        "https://dev.standards.identitykit.xyz",
        "https://demo.identitykit.xyz",
        "https://dev.demo.identitykit.xyz",
        "http://localhost:3001",
        "http://localhost:3002",
        "https://nfid.one",
        "https://dev.nfid.one",
        "https://app.icpswap.com",
        "https://bplw4-cqaaa-aaaag-qcb7q-cai.icp0.io",
        "https://oisy.com"
    ];
    public shared(msg) func setIcrc28TrustedOrigins(origins: [Text]) : async Result.Result<Bool, ()> {
        _assertAccessible(msg.caller);
        _checkAdminPermission(msg.caller);
        _icrc28_trusted_origins := origins;
        return #ok(true);
    };
    public func icrc28_trusted_origins() : async ICRCTypes.Icrc28TrustedOriginsResponse {
        return {trusted_origins = _icrc28_trusted_origins};
    };
    public query func icrc10_supported_standards() : async [{ url : Text; name : Text }] {
        return ICRC21.icrc10_supported_standards();
    };
    public shared func icrc21_canister_call_consent_message(request : ICRCTypes.Icrc21ConsentMessageRequest) : async ICRCTypes.Icrc21ConsentMessageResponse {
        return ICRC21.icrc21_canister_call_consent_message(request, _token0.address, _token1.address);
    };

    // --------------------------- claim fee ------------------------------------
    private stable var _claimLog : [Text] = [];
    private var _claimLogBuffer : Buffer.Buffer<Text> = Buffer.Buffer<Text>(0);
    public query func getClaimLog() : async [Text] { return Buffer.toArray(_claimLogBuffer); };
    // Lock for the read-mutate-deposit-zero sequence below. Currently the body has no `await`
    // so concurrency is impossible, but this guard makes the no-await invariant explicit and
    // protects against a future refactor that introduces an `await` mid-body (which would
    // otherwise race with concurrent swaps mutating swapFee0/1Repurchase).
    private var _isClaimingFees : Bool = false;
    private func _claimSwapFeeRepurchaseJob() : async () {
        if (_isClaimingFees) { _log("[WARN][_claimSwapFeeRepurchaseJob] already in progress; skipping"); return; };
        _isClaimingFees := true;
        let balance0 = _tokenAmountService.getSwapFee0Repurchase();
        let balance1 = _tokenAmountService.getSwapFee1Repurchase();
        if (balance0 > 0 or balance1 > 0) {
            _claimLogBuffer.add("{\"amount0\": \"" # debug_show(balance0) # "\", \"amount1\": \"" # debug_show(balance1) # "\", \"timestamp\": \"" # debug_show(BlockTimestamp.blockTimestamp()) # "\"}");
            if (not _tokenHolderService.deposit2(feeReceiverCid, _token0, balance0, _token1, balance1)) {
                _isClaimingFees := false;
                Prim.trap("Claim swap fee repurchase failed: tokenHolder.deposit2 feeReceiver=" # Principal.toText(feeReceiverCid) # ", balance0=" # Nat.toText(balance0) # ", balance1=" # Nat.toText(balance1));
            };
            _tokenAmountService.setTokenAmount0(_natSubClamp(_tokenAmountService.getTokenAmount0(), balance0));
            _tokenAmountService.setTokenAmount1(_natSubClamp(_tokenAmountService.getTokenAmount1(), balance1));
            _tokenAmountService.setSwapFee0Repurchase(0);
            _tokenAmountService.setSwapFee1Repurchase(0);
        };
        _isClaimingFees := false;
    };
    
    // clear failed logs older than 30 days everyday.
    private func _isTxFailed(transaction: Tx.Transaction): Bool {
        switch (transaction.action) {
            case (#Deposit(info)) { info.status == #Failed };
            case (#Withdraw(info)) { info.status == #Failed };
            case (#Refund(info)) { info.status == #Failed };
            case (#AddLiquidity(info)) { info.status == #Failed };
            case (#DecreaseLiquidity(info)) { info.status == #Failed };
            case (#Claim(info)) { info.status == #Failed };
            case (#Swap(info)) { info.status == #Failed };
            case (#OneStepSwap(info)) { info.status == #Failed };
            case (#TransferPosition(info)) { info.status == #Failed };
            case (#AddLimitOrder(info)) { info.status == #Failed };
            case (#RemoveLimitOrder(info)) { info.status == #Failed };
            case (#ExecuteLimitOrder(info)) { info.status == #Failed };
        };
    };
    // A refund the ledger reported as a duplicate already left the pool, so it is not owed to the user.
    private func _isDuplicateRefund(refundErr: ?Tx.Error): Bool {
        switch (refundErr) {
            case (?err) { Text.startsWith(err, #text "#Duplicate") };
            case (null) { false };
        };
    };
    // A failed withdraw or refund still in _txState has its balance deducted and not yet refunded.
    private func _isUnrefundedFailedWithdraw(transaction: Tx.Transaction): Bool {
        switch (transaction.action) {
            case (#Withdraw(info)) { info.status == #Failed };
            case (#Refund(info)) { info.status == #Failed and not _isDuplicateRefund(info.err) };
            case (#OneStepSwap(info)) { info.withdraw.status == #Failed };
            case (_) { false };
        };
    };
    private func _clearExpiredFailedTransactionJob(): async () {
        for((index, transaction) in _txState.getTransactions().vals()) {
            let age = Time.now() - transaction.timestamp;
            // Forward-only: a future-timestamped tx (clock skew) is not eligible for cleanup.
            if (age < 0) {
                _log("[WARN][_clearExpiredFailedTransactionJob] Future-timestamped tx detected (clock skew?): index=" # Nat.toText(index) # ", age_ns=" # debug_show(age));
            };
            // 30 days in nanoseconds
            if (age > 30 * 24 * 60 * 60 * 1000000000) {
                if (_isUnrefundedFailedWithdraw(transaction)) {
                    _log("[WARN][cleanupExpiredTransactions] Expired unrefunded failed withdraw kept for refund: index=" # Nat.toText(index) # ", action=" # debug_show(transaction.action));
                } else if (_isTxFailed(transaction)) {
                    switch (_txState.getTransaction(index)) {
                        case (null) { _log("[WARN][cleanupExpiredTransactions] Transaction not found: index=" # Nat.toText(index)); };
                        case (?_tx) { try { _pushSwapInfoCache(_txState.setFailed(index, "Expired")); } catch (e) { _log("[WARN][_clearExpiredFailedTransactionJob] Push swap info cache failed: index=" # Nat.toText(index) # ", error=" # Error.message(e)); }; };
                    };
                } else {
                    _log("[WARN][cleanupExpiredTransactions] Expired non-failed tx kept for investigation: index=" # Nat.toText(index) # ", action=" # debug_show(transaction.action));
                };
            };
        };
    };

    // sync token fee
    private func _syncTokenFeeJob() : async () { _token0Fee := await _token0Act.fee(); _token1Fee := await _token1Act.fee(); };
    
    let _jobService: Job.JobService = Job.JobService(_log);
    public shared({caller}) func stopJobs(names: [Text]) : async () {
        _checkAdminPermission(caller);
        _jobService.stopJobs(names);
    };
    public shared({caller}) func restartJobs(names: [Text]) : async () {
        _checkAdminPermission(caller);
        _jobService.restartJobs<system>(names);
    };
    public query func getJobs() : async { level: Job.Level; jobs: [Job.JobInfo] } {
        return _jobService.getJobs();
    };
    public shared({caller}) func activeJobs() : async () {
        _checkAdminPermission(caller);
        _jobService.active();
    };
    public shared({caller}) func forceRestartJobs() : async { level: Job.Level; jobs: [Job.JobInfo] } {
        _checkAdminPermission(caller);
        _jobService.forceRestartJobs<system>();
        return _jobService.getJobs();
    };
    _jobService.createJob<system>("SyncTokenFeeJob", 3600, _syncTokenFeeJob);
    _jobService.createJob<system>("WithdrawFeeJob", 3600 * 24 * 7, _claimSwapFeeRepurchaseJob);
    _jobService.createJob<system>("ClearExpiredTransferLogJob", 3600 * 24, _clearExpiredFailedTransactionJob);
    
    system func preupgrade() {
        _userPositionsEntries := Iter.toArray(_positionTickService.getUserPositions().entries());
        _positionsEntries := Iter.toArray(_positionTickService.getPositions().entries());
        _tickBitmapsEntries := Iter.toArray(_positionTickService.getTickBitmaps().entries());
        _ticksEntries := Iter.toArray(_positionTickService.getTicks().entries());
        _userPositionIdsEntries := Iter.toArray(_positionTickService.getUserPositionIds().entries());
        _allowancedUserPositionEntries := Iter.toArray(_positionTickService.getAllowancedUserPositions().entries());
        _recordState := _swapRecordService.getState();
        _tokenHolderState := _tokenHolderService.getState();
        _tokenAmountState := _tokenAmountService.getState();
        _claimLog := Buffer.toArray(_claimLogBuffer);
        _lowerLimitOrderEntries := Iter.toArray(_lowerLimitOrders.entries());
        _upperLimitOrderEntries := Iter.toArray(_upperLimitOrders.entries());
        _txsEntries := _txState.getTransactions();
        _txIndex := _txState.getIndex();
        _failedLimitOrders := Buffer.toArray(_failedLimitOrderBuffer);
        let _logSize = _debugLog.size();
        if (_logSize == _MAX_DEBUG_LOGS) {
            _debugLogArray := Array.tabulate<Text>(_logSize, func(i : Nat) : Text {
                _debugLog.get((_debugLogWriteIndex + i) % _MAX_DEBUG_LOGS)
            });
        } else {
            _debugLogArray := Buffer.toArray(_debugLog);
        };
    };

    system func postupgrade() {
        _canisterId := ?Principal.fromActor(this);
        _claimLogBuffer := Buffer.fromArray(_claimLog);
        for ((k,v) in _lowerLimitOrderEntries.vals()) { _lowerLimitOrders.put(k,v) };
        for ((k,v) in _upperLimitOrderEntries.vals()) { _upperLimitOrders.put(k,v) };
        _userPositionsEntries := [];
        _userPositionIdsEntries := [];
        _allowancedUserPositionEntries := [];
        _positionsEntries := [];
        _tickBitmapsEntries := [];
        _ticksEntries := [];
        _lowerLimitOrderEntries := [];
        _upperLimitOrderEntries := [];
        _failedLimitOrderBuffer := Buffer.fromArray(_failedLimitOrders);
        _failedLimitOrders := [];
        _debugLog := Buffer.fromArray(_debugLogArray);
        _debugLogWriteIndex := _debugLog.size();
        _debugLogArray := [];
        _txsEntries := [];
        _txIndex := 0;
        ignore Timer.setTimer<system>(#nanoseconds (0), _syncTokenFeeJob);
        if (not List.isNil(_withdrawQueue)) { _tryStartProcessing<system>(); };
        if (Option.isSome(_pendingExecution) or not List.isNil(_limitOrderStack)) {
            _pendingRetryCount := 0;
            ignore Timer.setTimer<system>(#nanoseconds(0), _autoDecrease);
        };
        _jobService.active();
    };
    
    private func _isQueryMethod(msg : Types.SwapPoolMsg) : Bool {
        switch (msg) {
            case (#allTokenBalance _) { true };
            case (#batchRefreshIncome _) { true };
            case (#checkOwnerOfUserPosition _) { true };
            case (#getAdmins _) { true };
            case (#getAvailabilityState _) { true };
            case (#getBlacklist _) { true };
            case (#getCachedTokenFee _) { true };
            case (#getClaimLog _) { true };
            case (#getDebugLog _) { true };
            case (#getFailedLimitOrders _) { true };
            case (#getFailedTransactions _) { true };
            case (#getFeeGrowthGlobal _) { true };
            case (#getHeldWithdraws _) { true };
            case (#getInitArgs _) { true };
            case (#getJobs _) { true };
            case (#getLimitOrderAvailabilityState _) { true };
            case (#getLimitOrderStack _) { true };
            case (#getLimitOrders _) { true };
            case (#getMode _) { true };
            case (#getPendingSyncData _) { true };
            case (#getPosition _) { true };
            case (#getPositions _) { true };
            case (#getSortedUserLimitOrders _) { true };
            case (#getSwapRecordState _) { true };
            case (#getTickBitmaps _) { true };
            case (#getTickInfos _) { true };
            case (#getTicks _) { true };
            case (#getTokenAmountState _) { true };
            case (#getTransactions _) { true };
            case (#getUserByPositionId _) { true };
            case (#getUserLimitOrders _) { true };
            case (#getUserPosition _) { true };
            case (#getUserPositionIds _) { true };
            case (#getUserPositionIdsByPrincipal _) { true };
            case (#getUserPositionWithTokenAmount _) { true };
            case (#getUserPositions _) { true };
            case (#getUserPositionsByPrincipal _) { true };
            case (#getUserUnusedBalance _) { true };
            case (#getUserWithdrawQueue _) { true };
            case (#getVersion _) { true };
            case (#getWithdrawQueueInfo _) { true };
            case (#icrc10_supported_standards _) { true };
            case (#metadata _) { true };
            case (#quote _) { true };
            case (#quoteForAll _) { true };
            case (#refreshIncome _) { true };
            case (#sumTick _) { true };
            case (_) { false };
        };
    };
    private func _isAnonymousAllowed(msg : Types.SwapPoolMsg) : Bool {
        switch (msg) {
            case (#icrc28_trusted_origins _) { true };
            case (_) { false };
        };
    };
    // Methods blocked in #WithdrawOnly. inspect only covers ingress, so each of these also checks
    // _isTradingAllowed itself to cover inter-canister callers.
    private func _isTradingMethod(msg : Types.SwapPoolMsg) : Bool {
        switch (msg) {
            case (#addLimitOrder _) { true };
            case (#deposit _) { true };
            case (#depositAllAndMint _) { true };
            case (#depositAndSwap _) { true };
            case (#depositFrom _) { true };
            case (#depositFromAndSwap _) { true };
            case (#increaseLiquidity _) { true };
            case (#mint _) { true };
            case (#swap _) { true };
            case (#withdrawMistransferBalance _) { true };
            case (_) { false };
        };
    };
    system func inspect({
        arg : Blob;
        caller : Principal;
        msg : Types.SwapPoolMsg;
    }) : Bool {
        if (_isBlacklisted(caller)) { return false; };
        // inspect only sees ingress update calls, so a query method arriving here would run replicated at the pool's expense.
        if (_isQueryMethod(msg)) {
            return CollectionUtils.arrayContains<Principal>(_admins, caller, Principal.equal) or Prim.isController(caller);
        };
        if (_isTradingMethod(msg) and not _isTradingAllowed(caller)) { return false; };
        if (_isAnonymousAllowed(msg)) {
            return _isAvailable(caller) and _hasPermission(msg, caller);
        };
        return _isAvailable(caller) and (not Principal.isAnonymous(caller)) and _hasPermission(msg, caller);
    };

};