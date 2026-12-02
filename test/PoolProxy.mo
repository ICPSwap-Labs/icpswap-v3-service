import Principal "mo:base/Principal";
import Result "mo:base/Result";
import Types "../src/Types";

// Non-privileged inter-canister caller for test-pool-security.sh. `inspect` only sees ingress
// messages, so these calls exercise the in-function withdraw-only checks in SwapPool.
actor PoolProxy {
    type Pool = actor {
        swap : shared (Types.SwapArgs) -> async Result.Result<Nat, Types.Error>;
        mint : shared (Types.MintArgs) -> async Result.Result<Nat, Types.Error>;
        depositFrom : shared (Types.DepositArgs) -> async Result.Result<Nat, Types.Error>;
        depositAndSwap : shared (Types.DepositAndSwapArgs) -> async Result.Result<Nat, Types.Error>;
        depositFromAndSwap : shared (Types.DepositAndSwapArgs) -> async Result.Result<Nat, Types.Error>;
        increaseLiquidity : shared (Types.IncreaseLiquidityArgs) -> async Result.Result<Nat, Types.Error>;
        addLimitOrder : shared (Types.LimitOrderArgs) -> async Result.Result<Bool, Types.Error>;
    };

    func pool(p : Principal) : Pool { actor (Principal.toText(p)) : Pool };

    public shared func swap(p : Principal, args : Types.SwapArgs) : async Text { debug_show (await pool(p).swap(args)) };
    public shared func mint(p : Principal, args : Types.MintArgs) : async Text { debug_show (await pool(p).mint(args)) };
    public shared func depositFrom(p : Principal, args : Types.DepositArgs) : async Text { debug_show (await pool(p).depositFrom(args)) };
    public shared func depositAndSwap(p : Principal, args : Types.DepositAndSwapArgs) : async Text { debug_show (await pool(p).depositAndSwap(args)) };
    public shared func depositFromAndSwap(p : Principal, args : Types.DepositAndSwapArgs) : async Text { debug_show (await pool(p).depositFromAndSwap(args)) };
    public shared func increaseLiquidity(p : Principal, args : Types.IncreaseLiquidityArgs) : async Text { debug_show (await pool(p).increaseLiquidity(args)) };
    public shared func addLimitOrder(p : Principal, args : Types.LimitOrderArgs) : async Text { debug_show (await pool(p).addLimitOrder(args)) };
};
