import Debug "mo:base/Debug";
import Nat "mo:base/Nat";
import Result "mo:base/Result";

import SafeUint "mo:commons/math/SafeUint";

import SqrtPriceMath "../src/libraries/SqrtPriceMath";

let Q96 = 79228162514264337593543950336;

func amount0(a : Nat, b : Nat, liquidity : Nat, roundUp : Bool) : Result.Result<Nat, Text> {
    SqrtPriceMath.getAmount0DeltaNat(SafeUint.Uint160(a), SafeUint.Uint160(b), SafeUint.Uint128(liquidity), roundUp);
};

func expectSame(name : Text, a : Nat, b : Nat, liquidity : Nat, roundUp : Bool) {
    let forward = amount0(a, b, liquidity, roundUp);
    let reversed = amount0(b, a, liquidity, roundUp);
    switch (forward, reversed) {
        case (#ok(x), #ok(y)) {
            if (x != y) {
                Debug.trap(name # " roundUp=" # debug_show (roundUp) # " forward " # Nat.toText(x) # " reversed " # Nat.toText(y));
            };
        };
        case _ {
            Debug.trap(name # " roundUp=" # debug_show (roundUp) # " forward " # debug_show (forward) # " reversed " # debug_show (reversed));
        };
    };
};

let cases : [(Text, Nat, Nat, Nat)] = [
    ("price 1 to 2", Q96, Q96 * 2, 1_000_000_000_000_000_000),
    ("price 1 to 1.0001", Q96, Q96 + Q96 / 10_000, 123_456_789_012_345),
    ("min to max", SqrtPriceMath.MIN_SQRT_RATIO, SqrtPriceMath.MAX_SQRT_RATIO, 1_000_000),
    ("small gap odd liquidity", Q96 / 3, Q96 / 3 + 7, 999_999_999_999_999_999),
];

for ((name, a, b, liquidity) in cases.vals()) {
    expectSame(name, a, b, liquidity, true);
    expectSame(name, a, b, liquidity, false);
};

switch (amount0(Q96, Q96, 1_000_000, true), amount0(Q96, Q96, 1_000_000, false)) {
    case (#ok(0), #ok(0)) {};
    case (up, down) { Debug.trap("equal prices " # debug_show (up) # " " # debug_show (down)) };
};

for (roundUp in [true, false].vals()) {
    switch (amount0(0, Q96, 1_000_000, roundUp), amount0(Q96, 0, 1_000_000, roundUp)) {
        case (#err(_), #err(_)) {};
        case (forward, reversed) {
            Debug.trap("zero price roundUp=" # debug_show (roundUp) # " forward " # debug_show (forward) # " reversed " # debug_show (reversed));
        };
    };
};

Debug.print("SqrtPriceMath.getAmount0DeltaNat ok");
