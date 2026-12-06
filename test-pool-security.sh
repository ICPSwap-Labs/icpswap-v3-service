#!/bin/bash
# set -e

# dfx 0.24.3 panics ("Failed to set stderr output color.: ColorOutOfRange") when TERM is
# unset/unknown in a non-interactive shell, which makes every `dfx` call return empty and
# silently breaks the whole harness. Pin a known-good terminal type.
export TERM=xterm-256color

# ========================= Test Utilities =========================
PASS_COUNT=0
FAIL_COUNT=0
FAILURES=""
TOTAL_START=$(date +%s)

pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    echo "\033[32m  [PASS] $1 \033[0m"
}

fail() {
    FAIL_COUNT=$((FAIL_COUNT + 1))
    FAILURES="$FAILURES\n  - $1"
    echo "\033[31m  [FAIL] $1 \033[0m"
}

step_header() {
    echo ""
    echo "\033[36m╔══════════════════════════════════════════════════════════════╗\033[0m"
    echo "\033[36m║  Step $1: $2\033[0m"
    echo "\033[36m╚══════════════════════════════════════════════════════════════╝\033[0m"
}

section_header() {
    echo ""
    echo "\033[33m──────────────────────────────────────────────────────────────\033[0m"
    echo "\033[33m  $1\033[0m"
    echo "\033[33m──────────────────────────────────────────────────────────────\033[0m"
}

summary() {
    TOTAL_END=$(date +%s)
    ELAPSED=$((TOTAL_END - TOTAL_START))
    echo ""
    echo "\033[36m╔══════════════════════════════════════════════════════════════╗\033[0m"
    echo "\033[36m║  TEST SUMMARY                                              ║\033[0m"
    echo "\033[36m╚══════════════════════════════════════════════════════════════╝\033[0m"
    echo "  Total:  $((PASS_COUNT + FAIL_COUNT))"
    echo "\033[32m  Passed: $PASS_COUNT \033[0m"
    if [ "$FAIL_COUNT" -gt 0 ]; then
        echo "\033[31m  Failed: $FAIL_COUNT \033[0m"
        echo "\033[31m  Failures: $FAILURES \033[0m"
    else
        echo "  Failed: 0"
    fi
    echo "  Time:   ${ELAPSED}s"
    echo ""
    if [ "$FAIL_COUNT" -gt 0 ]; then
        echo "\033[31m  RESULT: FAILED \033[0m"
    else
        echo "\033[32m  RESULT: ALL PASSED \033[0m"
    fi
    echo ""
}

# ========================= Setup =========================
section_header "Environment Setup"

dfx stop
rm -rf .dfx
mv dfx.json dfx.json.bak
cat > dfx.json <<- EOF
{
  "canisters": {
    "SwapPool": {
      "main": "./src/SwapPool.mo",
      "type": "motoko"
    },
    "SwapFeeReceiver": {
      "main": "./src/SwapFeeReceiver.mo",
      "type": "motoko"
    },
    "SwapFactory": {
      "main": "./src/SwapFactory.mo",
      "type": "motoko"
    },
    "SwapDataBackup": {
      "main": "./src/SwapDataBackup.mo",
      "type": "motoko"
    },
    "PasscodeManager": {
      "main": "./src/PasscodeManager.mo",
      "type": "motoko"
    },
    "PositionIndex": {
      "main": "./src/PositionIndex.mo",
      "type": "motoko",
      "dependencies": ["SwapFactory"]
    },
    "TrustedCanisterManager": {
      "main": "./src/TrustedCanisterManager.mo",
      "type": "motoko"
    },
    "SwapPoolInstaller": {
      "main": "./src/SwapPoolInstaller.mo",
      "type": "motoko"
    },
    "Test": {
      "main": "./test/Test.mo",
      "type": "motoko"
    },
    "PoolProxy": {
      "main": "./test/PoolProxy.mo",
      "type": "motoko"
    },
    "DIP20A": {
      "wasm": "./test/dip20/lib.wasm",
      "type": "custom",
      "candid": "./test/dip20/lib.did"
    },
    "DIP20B": {
      "wasm": "./test/dip20/lib.wasm",
      "type": "custom",
      "candid": "./test/dip20/lib.did"
    },
    "DIP20C": {
      "wasm": "./test/dip20/lib.wasm",
      "type": "custom",
      "candid": "./test/dip20/lib.did"
    },
    "ICRC2": {
      "wasm": "./test/icrc2/icrc2.wasm",
      "type": "custom",
      "candid": "./test/icrc2/icrc2.did"
    }
  },
  "defaults": { "build": { "packtool": "vessel sources" } }, "networks": { "local": { "bind": "127.0.0.1:8000", "type": "ephemeral" } }, "version": 1
}
EOF

dfx start --clean --background
echo "  Creating all canisters..."
dfx canister create --all
echo "  Building all canisters..."
dfx build
echo ""

TOTAL_SUPPLY="1000000000000000000"
TRANS_FEE="0";
MINTER_PRINCIPAL="$(dfx identity get-principal)"
MINTER_WALLET="$(dfx identity get-wallet)"

# ========================= Install Canisters =========================
section_header "Installing Canisters"

echo "  Installing ICRC2..."
dfx canister install ICRC2 --argument="( record {name = \"ICRC2\"; symbol = \"ICRC2\"; decimals = 8; fee = 0; max_supply = 1_000_000_000_000; initial_balances = vec {record {record {owner = principal \"$MINTER_PRINCIPAL\";subaccount = null;};1_000_000_000}};min_burn_amount = 10_000;minting_account = null;advanced_settings = null; })"
echo "  Installing DIP20A & DIP20B..."
dfx canister install DIP20A --argument="(\"DIPA Logo\", \"DIPA\", \"DIPA\", 8, $TOTAL_SUPPLY, principal \"$MINTER_PRINCIPAL\", $TRANS_FEE)"
dfx canister install DIP20B --argument="(\"DIPB Logo\", \"DIPB\", \"DIPB\", 8, $TOTAL_SUPPLY, principal \"$MINTER_PRINCIPAL\", $TRANS_FEE)"
dfx canister install DIP20C --argument="(\"DIPC Logo\", \"DIPC\", \"DIPC\", 8, $TOTAL_SUPPLY, principal \"$MINTER_PRINCIPAL\", $TRANS_FEE)"
echo "  Installing SwapFeeReceiver..."
dfx canister install SwapFeeReceiver --argument="(principal \"$(dfx canister id SwapFactory)\", record {address=\"$(dfx canister id ICRC2)\"; standard=\"ICRC2\"}, record {address=\"$(dfx canister id ICRC2)\"; standard=\"ICRC2\"}, principal \"$MINTER_PRINCIPAL\")"
echo "  Installing TrustedCanisterManager..."
dfx canister install TrustedCanisterManager --argument="(null)"
echo "  Installing Test..."
dfx canister install Test
echo "  Installing PoolProxy..."
dfx canister install PoolProxy
echo "  Installing SwapDataBackup..."
dfx canister install SwapDataBackup --argument="(principal \"$(dfx canister id SwapFactory)\", null)"
echo "  Installing SwapFactory..."
dfx canister install SwapFactory --argument="(principal \"$(dfx canister id SwapFeeReceiver)\", principal \"$(dfx canister id PasscodeManager)\", principal \"$(dfx canister id TrustedCanisterManager)\", principal \"$(dfx canister id SwapDataBackup)\", opt principal \"$MINTER_PRINCIPAL\", principal \"$(dfx canister id PositionIndex)\")"
echo "  Installing PositionIndex..."
dfx canister install PositionIndex --argument="(principal \"$(dfx canister id SwapFactory)\")"
dfx canister install PasscodeManager --argument="(principal \"$(dfx canister id ICRC2)\", 100000000, principal \"$(dfx canister id SwapFactory)\", principal \"$MINTER_PRINCIPAL\")"

dipAId=`dfx canister id DIP20A`
dipBId=`dfx canister id DIP20B`
dipCId=`dfx canister id DIP20C`
testId=`dfx canister id Test`
swapFactoryId=`dfx canister id SwapFactory`
positionIndexId=`dfx canister id PositionIndex`
swapFeeReceiverId=`dfx canister id SwapFeeReceiver`
zeroForOne="true"

# ========================= Setup SwapPoolInstaller =========================
section_header "Setting up SwapPoolInstaller"

dfx deploy SwapPoolInstaller --argument="(principal \"$(dfx canister id SwapFactory)\", principal \"$(dfx canister id SwapFactory)\", principal \"$(dfx canister id PositionIndex)\")"
dfx canister update-settings SwapPoolInstaller --add-controller "$swapFactoryId"
dfx canister update-settings SwapPoolInstaller --remove-controller "$MINTER_WALLET"
MODULE_HASH=$(dfx canister call SwapPoolInstaller getStatus | sed -n 's/.*moduleHash = opt blob "\(.*\)".*/\1/p')
dfx canister call SwapFactory setInstallerModuleHash "(blob \"$MODULE_HASH\")"
dfx canister call SwapFactory getInstallerModuleHash
dfx canister call SwapFactory addPoolInstallers "(vec {record {canisterId = principal \"$(dfx canister id SwapPoolInstaller)\"; subnet = \"mainnet\"; subnetType = \"mainnet\"; weight = 100: nat};})"
dfx canister call SwapFactory removePoolInstaller "(principal \"$(dfx canister id SwapPoolInstaller)\")"
dfx canister call SwapFactory addPoolInstallers "(vec {record {canisterId = principal \"$(dfx canister id SwapPoolInstaller)\"; subnet = \"mainnet\"; subnetType = \"mainnet\"; weight = 100: nat};})"
dfx canister deposit-cycles 50698725619460 SwapPoolInstaller

echo "  Uploading WASM..."
if [ ! -f "./upload-pool-wasm.sh" ]; then
    echo "  Error: upload-pool-wasm.sh not found"
    exit 1
fi
chmod +x ./upload-pool-wasm.sh
sh ./upload-pool-wasm.sh
dfx canister call SwapFactory setCreatePoolEnabled "(true)"

if [[ "$dipAId" < "$dipBId" ]]; then
    token0="$dipAId"
    token1="$dipBId"
else
    token0="$dipBId"
    token1="$dipAId"
fi
echo ""
echo "  token0: $token0"
echo "  token1: $token1"

# ========================= Helper Functions =========================

function balanceOf()
{
    if [ $3 = "null" ]; then
        subaccount="null"
    else
        subaccount="opt principal \"$3\""
    fi
    balance=`dfx canister call Test testTokenAdapterBalanceOf "(\"$1\", \"DIP20\", principal \"$2\", $subaccount)"`
    echo $balance
}

function create_pool()
{
    poolFee=${2:-3000}
    section_header "Creating Pool (sqrtPriceX96=$1, fee=$poolFee)"
    dfx canister call ICRC2 icrc2_approve "(record{amount=1000000000000;created_at_time=null;expected_allowance=null;expires_at=null;fee=null;from_subaccount=null;memo=null;spender=record {owner= principal \"$(dfx canister id PasscodeManager)\";subaccount=null;}})"
    dfx canister call PasscodeManager depositFrom "(record {amount=100000000;fee=0;})"
    dfx canister call PasscodeManager requestPasscode "(principal \"$token0\", principal \"$token1\", $poolFee)"

    result=`dfx canister call SwapFactory createPool "(record {subnet = opt \"mainnet\"; token0 = record {address = \"$token0\"; standard = \"DIP20\";}; token1 = record {address = \"$token1\"; standard = \"DIP20\";}; fee = $poolFee; sqrtPriceX96 = \"$1\"})"`
    if [[ ! "$result" =~ " ok = record " ]]; then
        fail "create_pool: $result"
        poolId=""
        return
    fi
    poolId=`echo $result | awk -F"canisterId = principal \"" '{print $2}' | awk -F"\";" '{print $1}'`
    dfx canister call $dipAId approve "(principal \"$poolId\", $TOTAL_SUPPLY)"
    dfx canister call $dipBId approve "(principal \"$poolId\", $TOTAL_SUPPLY)"
    dfx canister call $dipCId approve "(principal \"$poolId\", $TOTAL_SUPPLY)"
    dfx canister call PositionIndex updatePoolIds
    dfx canister call PasscodeManager transferValidate "(principal \"$poolId\", 100000000)"
    dfx canister call PasscodeManager transfer "(principal \"$poolId\", 100000000)"
    echo "  Pool created: $poolId"
}

function deposit()
{
    result=`dfx canister call $poolId depositFrom "(record {token = \"$1\"; amount = $2: nat; fee = $TRANS_FEE: nat; })"`
    result=${result//"_"/""}
    if [[ "$result" =~ "$2" ]]; then
        echo "  deposit $1 ok ($2)"
    else
        echo "\033[31m  deposit $1 FAILED: $result \033[0m"
    fi
}

function mint()
{
    deposit $token0 $3
    deposit $token1 $5
    result=`dfx canister call $poolId mint "(record { token0 = \"$token0\"; token1 = \"$token1\"; fee = 3000: nat; tickLower = $1: int; tickUpper = $2: int; amount0Desired = \"$3\"; amount1Desired = \"$5\"; })"`
    info=`dfx canister call $poolId metadata`
    info=${info//"_"/""}
    if [[ "$info" =~ "$7" ]] && [[ "$info" =~ "$8" ]] && [[ "$info" =~ "$9" ]]; then
        pass "mint (liquidity=$7, tick=$8)"
    else
        fail "mint: expected liquidity=$7 tick=$8 sqrtPrice=$9, got: $info"
    fi
    dfx canister call PositionIndex addPoolId "(\"$poolId\")"
}

function increase()
{
    deposit $token0 $2
    deposit $token1 $4
    result=`dfx canister call $poolId increaseLiquidity "(record { positionId = $1 :nat; amount0Desired = \"$2\"; amount1Desired = \"$4\"; })"`
    info=`dfx canister call $poolId metadata`
    info=${info//"_"/""}
    if [[ "$info" =~ "$6" ]] && [[ "$info" =~ "$7" ]] && [[ "$info" =~ "$8" ]]; then
        pass "increase (positionId=$1, liquidity=$6)"
    else
        fail "increase: expected liquidity=$6 tick=$7 sqrtPrice=$8, got: $info"
    fi
}

function decrease()
{
    result=`dfx canister call $poolId decreaseLiquidity "(record { positionId = $1 :nat; liquidity = \"$2\"; })"`

    sleep 10

    result=`dfx canister call $poolId getUserUnusedBalance "(principal \"$MINTER_PRINCIPAL\")"`
    withdrawAmount0=$(echo "$result" | sed -n 's/.*balance0 = \([0-9_]*\) : nat.*/\1/p' | sed 's/[^0-9]//g')
    withdrawAmount1=$(echo "$result" | sed -n 's/.*balance1 = \([0-9_]*\) : nat.*/\1/p' | sed 's/[^0-9]//g')

    if [ "$withdrawAmount0" -ne 0 ]; then
        dfx canister call $poolId withdraw "(record {token = \"$token0\"; fee = $TRANS_FEE: nat; amount = $withdrawAmount0: nat;})" > /dev/null 2>&1
    fi
    if [ "$withdrawAmount1" -ne 0 ]; then
        dfx canister call $poolId withdraw "(record {token = \"$token1\"; fee = $TRANS_FEE: nat; amount = $withdrawAmount1: nat;})" > /dev/null 2>&1
    fi

    sleep 2

    info=`dfx canister call $poolId metadata`
    info=${info//"_"/""}
    if [[ "$info" =~ "$5" ]] && [[ "$info" =~ "$6" ]] && [[ "$info" =~ "$7" ]]; then
        pass "decrease (positionId=$1, liquidity=$5)"
    else
        fail "decrease: expected liquidity=$5 tick=$6 sqrtPrice=$7, got: $info"
    fi
    dfx canister call PositionIndex removePoolId "(\"$poolId\")"
}

function natResult()
{
    echo "$1" | tr -d '\n' | sed -n 's/.*ok = \([0-9_]*\) : nat.*/\1/p' | sed 's/[^0-9]//g'
}

# Must run against the same pool state as the swap it is compared with.
function checkQuote()
{
    quoted="$(natResult "$2")"
    actual="$(natResult "$3")"
    if [ -n "$quoted" ] && [ "$quoted" = "$actual" ]; then
        pass "$1 quote matches amountOut ($actual)"
    else
        fail "$1 quote mismatch: quote=$2 actual=$3"
    fi
}

function quoteOnly()
{
    result=`dfx canister call --query $poolId quote "(record { zeroForOne = $1; amountIn = \"$2\"; amountOutMinimum = \"0\"; })"`
    quoted="$(natResult "$result")"
    if [ "$quoted" = "$3" ]; then
        pass "quote (zeroForOne=$1, amountIn=$2) = $3"
    else
        fail "quote (zeroForOne=$1, amountIn=$2): expected $3, got: $result"
    fi
}

function swap()
{
    deposit $1 $2
    if [[ "$1" =~ "$token0" ]]; then
        quoteResult=`dfx canister call --query $poolId quote "(record { zeroForOne = true; amountIn = \"$3\"; amountOutMinimum = \"$4\"; })"`
        result=`dfx canister call $poolId swap "(record { zeroForOne = true; amountIn = \"$3\"; amountOutMinimum = \"$4\"; })"`
    else
        quoteResult=`dfx canister call --query $poolId quote "(record { zeroForOne = false; amountIn = \"$3\"; amountOutMinimum = \"$4\"; })"`
        result=`dfx canister call $poolId swap "(record { zeroForOne = false; amountIn = \"$3\"; amountOutMinimum = \"$4\"; })"`
    fi
    checkQuote "swap (amountIn=$3)" "$quoteResult" "$result"

    result=`dfx canister call $poolId getUserUnusedBalance "(principal \"$MINTER_PRINCIPAL\")"`
    withdrawAmount0=$(echo "$result" | sed -n 's/.*balance0 = \([0-9_]*\) : nat.*/\1/p' | sed 's/[^0-9]//g')
    withdrawAmount1=$(echo "$result" | sed -n 's/.*balance1 = \([0-9_]*\) : nat.*/\1/p' | sed 's/[^0-9]//g')

    dfx canister call $poolId withdraw "(record {token = \"$token0\"; fee = $TRANS_FEE: nat; amount = $withdrawAmount0: nat;})" > /dev/null 2>&1
    dfx canister call $poolId withdraw "(record {token = \"$token1\"; fee = $TRANS_FEE: nat; amount = $withdrawAmount1: nat;})" > /dev/null 2>&1

    sleep 2

    token0BalanceResult="$(balanceOf $token0 $MINTER_PRINCIPAL null)"
    token1BalanceResult="$(balanceOf $token1 $MINTER_PRINCIPAL null)"
    info=`dfx canister call $poolId metadata`
    info=${info//"_"/""}
    token0BalanceResult=${token0BalanceResult//"_"/""}
    token1BalanceResult=${token1BalanceResult//"_"/""}
    if [[ "$info" =~ "$5" ]] && [[ "$info" =~ "$6" ]] && [[ "$info" =~ "$7" ]] && [[ "$token0BalanceResult" =~ "$8" ]] && [[ "$token1BalanceResult" =~ "$9" ]]; then
        pass "swap (amountIn=$3, liquidity=$5, tick=$6)"
    else
        fail "swap: expected liquidity=$5 tick=$6 bal0=$8 bal1=$9, got: $info bal0=$token0BalanceResult bal1=$token1BalanceResult"
    fi
}

function oneStepSwap()
{
    if [[ "$1" =~ "$token0" ]]; then
        quoteResult=`dfx canister call --query $poolId quote "(record { zeroForOne = true; amountIn = \"$3\"; amountOutMinimum = \"$4\"; })"`
        result=`dfx canister call $poolId depositFromAndSwap "(record { zeroForOne = true; amountIn = \"$3\"; amountOutMinimum = \"$4\"; tokenInFee = $TRANS_FEE: nat; tokenOutFee = $TRANS_FEE: nat; })"`
    else
        quoteResult=`dfx canister call --query $poolId quote "(record { zeroForOne = false; amountIn = \"$3\"; amountOutMinimum = \"$4\"; })"`
        result=`dfx canister call $poolId depositFromAndSwap "(record { zeroForOne = false; amountIn = \"$3\"; amountOutMinimum = \"$4\"; tokenInFee = $TRANS_FEE: nat; tokenOutFee = $TRANS_FEE: nat; })"`
    fi
    checkQuote "oneStepSwap (amountIn=$3)" "$quoteResult" "$result"

    result=`dfx canister call $poolId getUserUnusedBalance "(principal \"$MINTER_PRINCIPAL\")"`
    withdrawAmount0=$(echo "$result" | sed -n 's/.*balance0 = \([0-9_]*\) : nat.*/\1/p' | sed 's/[^0-9]//g')
    withdrawAmount1=$(echo "$result" | sed -n 's/.*balance1 = \([0-9_]*\) : nat.*/\1/p' | sed 's/[^0-9]//g')

    dfx canister call $poolId withdraw "(record {token = \"$token0\"; fee = $TRANS_FEE: nat; amount = $withdrawAmount0: nat;})" > /dev/null 2>&1
    dfx canister call $poolId withdraw "(record {token = \"$token1\"; fee = $TRANS_FEE: nat; amount = $withdrawAmount1: nat;})" > /dev/null 2>&1

    sleep 2

    token0BalanceResult="$(balanceOf $token0 $MINTER_PRINCIPAL null)"
    token1BalanceResult="$(balanceOf $token1 $MINTER_PRINCIPAL null)"
    info=`dfx canister call $poolId metadata`
    info=${info//"_"/""}
    token0BalanceResult=${token0BalanceResult//"_"/""}
    token1BalanceResult=${token1BalanceResult//"_"/""}
    if [[ "$info" =~ "$5" ]] && [[ "$info" =~ "$6" ]] && [[ "$info" =~ "$7" ]] && [[ "$token0BalanceResult" =~ "$8" ]] && [[ "$token1BalanceResult" =~ "$9" ]]; then
        pass "oneStepSwap (amountIn=$3, liquidity=$5, tick=$6)"
    else
        fail "oneStepSwap: expected liquidity=$5 tick=$6 bal0=$8 bal1=$9, got: $info bal0=$token0BalanceResult bal1=$token1BalanceResult"
    fi
}

function checkRepurchase()
{
    result=`dfx canister call $poolId getTokenAmountState`
    result=${result//"_"/""}
    if [[ "$result" =~ "swapFee0Repurchase = $1 :" ]] && [[ "$result" =~ "swapFee1Repurchase = $2 :" ]]; then
        pass "checkRepurchase (swapFee0Repurchase=$1, swapFee1Repurchase=$2)"
    else
        fail "checkRepurchase: expected swapFee0Repurchase=$1 swapFee1Repurchase=$2, got: $result"
    fi
}

function checkBalance()
{
    sleep 2
    token0BalanceResult="$(balanceOf $token0 $MINTER_PRINCIPAL null)"
    token1BalanceResult="$(balanceOf $token1 $MINTER_PRINCIPAL null)"
    token0BalanceResult=${token0BalanceResult//"_"/""}
    token1BalanceResult=${token1BalanceResult//"_"/""}
    if [[ "$token0BalanceResult" =~ "$1" ]] && [[ "$token1BalanceResult" =~ "$2" ]]; then
        pass "checkBalance (token0=$1, token1=$2)"
    else
        fail "checkBalance: expected token0=$1 token1=$2, got token0=$token0BalanceResult token1=$token1BalanceResult"
    fi
}

# ========================= Test Cases =========================

function testMintSwap()
{
    create_pool 274450166607934908532224538203
    # Pools start in #WithdrawOnly; this suite exercises normal trading.
    dfx canister call $poolId setMode "(variant { Normal })"

    step_header 0 "Stop sync jobs"
    dfx canister call $poolId stopJobs "(vec {\"SyncTrxsJob\";})"

    step_header 1 "Mint initial position"
    mint -23040 46080 100000000000 92884678893 1667302813453 1573153132015 529634421680 24850 274450166607934908532224538203
    checkBalance 999999900000000000 999998332697186547

    step_header 2 "OneStepSwap (token0 -> token1)"
    oneStepSwap $token0 100000000000 100000000000 658322113914 529634421680 14808 166123716848874888729218662825 999999800000000000 999999056851511853

    step_header 3 "Swap (token1 -> token0)"
    swap $token1 200300000000 200300000000 34999517311 529634421680 18116 195996761539654227777570705349 999999838499469043 999998856551511853

    step_header 4 "Mint second position"
    mint -16080 92220 2340200000000 2228546458622 12026457043801 11272984126445 6464892363717 18116 195996761539654227777570705349
    checkBalance 999997498299469043 999986830094468052

    step_header 5 "OneStepSwap large (token1 -> token0)"
    oneStepSwap $token1 900934100000000 900934100000000 2274000482681 0 887271 1461446703485210103287273052203988822378723970341 999999999699999993 999398897657090959

    step_header 6 "Swap (token0 -> token1)"
    swap $token0 10000000000 10000000000 78411589305243 5935257942037 89098 6815937996742481301561907102830 999999989699999993 999485150405326727

    step_header 7 "Mint third position"
    mint 45000 115140 109232300000000 102249810937012 988000352041693230 931015571568576453 12913790762040195 89098 6815937996742481301561907102830
    checkBalance 999890757399999993 11484798363633497

    step_header 8 "Swap (token0 -> token1)"
    swap $token0 20000000000 20000000000 134142648626931 12913790762040195 89095 6815032711583577861813878240260 999890737399999993 11632355277123122

    step_header 9 "OneStepSwap large (token0 -> token1)"
    oneStepSwap $token0 200203100000000 200203100000000 576342038450924726 12913790762040195 72181 2925487520681317622364346051650 999690534299999993 645608597573140321

    step_header 10 "Decrease position 3"
    decrease 3 12907855504098158 292494852582912 329709405464581002 5935257942037 72181 2925487520681317622364346051650
    checkBalance 999999777597581659 999776597617446358

    step_header 11 "Decrease position 2"
    decrease 2 5935257942037 94237330101 205255638225991 0 72181 2925487520681317622364346051650
    checkBalance 999999879560139991 999994501171456264

    step_header 12 "Swap (token0 -> token1)"
    swap $token0 200000000000 200000000000 381035193378 529634421680 14832 166321252212714690643584399335 999999679560139991 999998692558583422

    step_header 14 "Mint position (token0 only, out of range)"
    mint 52980 92100 1000200000000 1000200000000 0 0 529634421680 14832 166321252212714690643584399335
    checkBalance 999998679360139991 999998692558583422

    step_header 15 "OneStepSwap (token1 -> token0)"
    oneStepSwap $token1 4924352000000 4924352000000 184529093407 16470362268400 53041 1123584027070855708721216766866 999998882342142739 999993768206583422

    step_header 16 "Mint position (token0 only, out of range)"
    mint 99060 104340 2049400000000 2049400000000 0 0 16470362268400 53041 1123584027070855708721216766866
    checkBalance 999996832942142739 999993768206583422

    step_header 17 "Swap large (token1 -> token0)"
    swap $token1 1485050200000000 1485050200000000 909090550569 1250435266521266 99067 11220156202796378238345461253400 999997832941748365 998508718006583422

    step_header 18 "Swap (token0 -> token1)"
    swap $token0 1011995000000 1011995000000 1347093299165243 529634421680 44143 720104365939390610499544462530 999996820946748365 999990520635665190

    step_header 19 "Decrease position 1"
    decrease 1 132408605420 666394000 1099859408249 397225816260 44143 720104365939390610499544462530
    checkBalance 999996823024044630 999991702435104675

    step_header 20 "Swap (token0 -> token1)"
    swap $token0 29300000000 29300000000 1314921229992 397225816260 33905 431611857389378483182039517039 999996793724044630 999993148848457667

    step_header 21 "Increase position 1"
    increase 1 20300000000 18227981755 1244701317746 1176893828604 639777973999 33905 431611857389378483182039517039
    checkBalance 999996773424044630 999991904147139921

    step_header 22 "Swap massive (token1 -> token0)"
    dfx canister call $dipAId approve "(principal \"$poolId\", $TOTAL_SUPPLY)"
    dfx canister call $dipBId approve "(principal \"$poolId\", $TOTAL_SUPPLY)"
    swap $token1 515977001200000000 515977001200000000 282104104996 0 887271 1461446703485210103287273052203988822378723970341 999999876569199587 944931590370419639

    step_header 23 "Swap (token0 -> token1)"
    swap $token0 1000000000 1000000000 30792199830315 1250435266521266 104337 14602149588923138925101933711806 999999875569199587 944965461790232986

    step_header 24 "Swap (token1 -> token0)"
    swap $token1 33969900000000 33969900000000 906271879 1250435266521266 104339 14604295480606908301311147523433 999999876566098654 944931491890232986

    step_header 25 "Swap small (token1 -> token0)"
    swap $token1 3435320000 3435320000 91635 1250435266521266 104339 14604295697617397560526319750504 999999876566199453 944931488454912986

    step_header 26 "Quote massive, both directions (no state change)"
    quoteOnly true 1000000000000000000000000000000 54898415970050330
    quoteOnly false 1000000000000000000000000000000 132

    step_header 27 "Check accumulated repurchase fees"
    checkRepurchase 120340676151 355402041901
};

# Extract a nat/int field from a metadata candid string. Anchors on a leading
# space so `liquidity` never matches inside `maxLiquidityPerTick`.
function metaField()
{
    echo "$2" | grep -oE " $1 = -?[0-9_]+" | head -1 | sed -E "s/ $1 = //" | tr -d '_'
}

# ================= Security regression: zero-output swap must be rejected =================
# A swap that produces zero output must not move the pool price, because _executeSwap only
# charges the caller when the output is > 0. Pre-fix, such a swap (e.g. in a zero-liquidity
# pool, or a tiny swap that rounds the output to 0 in a narrow pool) moved the global price
# for free, enabling price manipulation that drains low-liquidity pools.
function testZeroOutputSwapRejected()
{
    # Use a distinct fee tier (500 -> tickSpacing 10) so this is its own pool, independent of
    # any pool created by the regression suite for the same token pair.
    create_pool 274450166607934908532224538203 500

    if [ -z "$poolId" ]; then fail "attack setup: pool was not created"; return; fi
    dfx canister call $poolId setMode "(variant { Normal })"

    step_header 0 "Stop sync jobs"
    dfx canister call $poolId stopJobs "(vec {\"SyncTrxsJob\";})"

    section_header "Attack: swap in a zero-liquidity pool must be rejected"

    # Snapshot pool price/tick before the attack (pool has no liquidity yet).
    metaBefore=`dfx canister call $poolId metadata`
    sqrtBefore=`metaField sqrtPriceX96 "$metaBefore"`
    tickBefore=`metaField tick "$metaBefore"`
    liqBefore=`metaField liquidity "$metaBefore"`
    echo "  before: sqrtPriceX96=$sqrtBefore tick=$tickBefore liquidity=$liqBefore"
    if [ -z "$sqrtBefore" ]; then fail "attack setup: could not read pool metadata (sqrtPriceX96 empty)"; return; fi
    if [ "$liqBefore" = "0" ]; then pass "pool starts with zero liquidity"; else fail "expected zero liquidity, got $liqBefore"; fi

    # Deposit token0 so the pool-side balance check passes; this commits to the ledger.
    deposit $token0 100000000000
    balBefore=`dfx canister call $poolId getUserUnusedBalance "(principal \"$MINTER_PRINCIPAL\")"`
    balBefore=${balBefore//"_"/""}

    # The manipulation swap. Pre-fix: returns ok(0), pushes price to the MIN extreme, charges nothing.
    atkResult=`dfx canister call $poolId swap "(record { zeroForOne = true; amountIn = \"100000000000\"; amountOutMinimum = \"0\"; })" 2>&1`
    echo "  swap result: $atkResult"
    if echo "$atkResult" | grep -qi "Swap output is zero"; then
        pass "zero-output swap rejected with explicit error"
    elif echo "$atkResult" | grep -qiE "reject|trap|error"; then
        pass "zero-output swap rejected (trapped)"
    else
        fail "zero-output swap was NOT rejected: $atkResult"
    fi

    # Price/tick must be unchanged by the rejected swap.
    metaAfter=`dfx canister call $poolId metadata`
    sqrtAfter=`metaField sqrtPriceX96 "$metaAfter"`
    tickAfter=`metaField tick "$metaAfter"`
    if [ "$sqrtBefore" = "$sqrtAfter" ] && [ "$tickBefore" = "$tickAfter" ]; then
        pass "pool price/tick unchanged after rejected swap (sqrt=$sqrtAfter tick=$tickAfter)"
    else
        fail "rejected swap MOVED price: before(sqrt=$sqrtBefore tick=$tickBefore) after(sqrt=$sqrtAfter tick=$tickAfter)"
    fi

    # Caller must not have been charged.
    balAfter=`dfx canister call $poolId getUserUnusedBalance "(principal \"$MINTER_PRINCIPAL\")"`
    balAfter=${balAfter//"_"/""}
    if [ "$balBefore" = "$balAfter" ]; then
        pass "caller balance unchanged after rejected swap (not charged)"
    else
        fail "caller balance changed by rejected swap: before=$balBefore after=$balAfter"
    fi

    section_header "Regression: a real swap against real liquidity still works"

    # Mint an in-range position so the pool has active liquidity.
    deposit $token0 100000000000
    deposit $token1 92884678893
    dfx canister call $poolId mint "(record { token0 = \"$token0\"; token1 = \"$token1\"; fee = 3000: nat; tickLower = -23040: int; tickUpper = 46080: int; amount0Desired = \"100000000000\"; amount1Desired = \"92884678893\"; })" > /dev/null
    metaMint=`dfx canister call $poolId metadata`
    liqMint=`metaField liquidity "$metaMint"`
    sqrtPre=`metaField sqrtPriceX96 "$metaMint"`
    if [ -n "$liqMint" ] && [ "$liqMint" != "0" ]; then pass "liquidity minted ($liqMint)"; else fail "mint produced no liquidity"; fi

    # A normal swap must succeed, return > 0, and move the price.
    deposit $token0 100000000000
    normalResult=`dfx canister call $poolId swap "(record { zeroForOne = true; amountIn = \"100000000000\"; amountOutMinimum = \"0\"; })" 2>&1`
    outAmt=`natResult "$normalResult"`
    echo "  normal swap result: $normalResult"
    if [ -n "$outAmt" ] && [ "$outAmt" != "0" ]; then pass "normal swap succeeded, output=$outAmt"; else fail "normal swap failed/zero: $normalResult"; fi
    metaPost=`dfx canister call $poolId metadata`
    sqrtPost=`metaField sqrtPriceX96 "$metaPost"`
    if [ -n "$sqrtPost" ] && [ "$sqrtPre" != "$sqrtPost" ]; then pass "normal swap moved price ($sqrtPre -> $sqrtPost)"; else fail "normal swap did not move price (pre=$sqrtPre post=$sqrtPost)"; fi
}

# ================= Withdraw-only mode =================
# Blocked ingress calls are refused by `inspect` (IC0503 "canister_inspect_message explicitly refused
# message"); blocked inter-canister calls and queries return the in-function "withdraw-only" error.
function expectBlocked() { if echo "$2" | grep -qiE "withdraw-only|inspect_message explicitly refused"; then pass "$1 blocked"; else fail "$1 NOT blocked: $2"; fi; }
function expectModeErr() { if echo "$2" | grep -qi "withdraw-only"; then pass "$1 returns withdraw-only error"; else fail "$1: expected withdraw-only error, got: $2"; fi; }
function expectOk() { if echo "$2" | grep -qE "ok = |Ok = "; then pass "$1"; else fail "$1 failed: $2"; fi; }
function expectMode() { m=`dfx canister call --query $poolId getMode 2>&1`; if echo "$m" | grep -q "$2"; then pass "$1 (mode=$2)"; else fail "$1: expected mode $2, got: $m"; fi; }

function testWithdrawOnlyMode()
{
    # Distinct fee tier (10000 -> tickSpacing 200) so this is its own pool.
    create_pool 274450166607934908532224538203 10000
    if [ -z "$poolId" ]; then fail "mode setup: pool was not created"; return; fi
    dfx canister call $poolId stopJobs "(vec {\"SyncTrxsJob\";})" > /dev/null

    # A regular (non-admin, non-controller, non-whitelisted) user, kept in its own dfx config root.
    USER_DFX_ROOT=`mktemp -d`
    function udfx() { DFX_CONFIG_ROOT="$USER_DFX_ROOT" dfx "$@"; }
    USER_PRINCIPAL=`udfx identity get-principal 2>/dev/null | tail -1`
    echo "  user=$USER_PRINCIPAL minter=$MINTER_PRINCIPAL proxy=`dfx canister id PoolProxy`"
    if [ -z "$USER_PRINCIPAL" ] || [ "$USER_PRINCIPAL" = "$MINTER_PRINCIPAL" ]; then fail "mode setup: no separate user identity"; return; fi
    dfx canister call $token0 transfer "(principal \"$USER_PRINCIPAL\", 1000000000000: nat)" > /dev/null
    dfx canister call $token1 transfer "(principal \"$USER_PRINCIPAL\", 1000000000000: nat)" > /dev/null
    udfx canister call $token0 approve "(principal \"$poolId\", 1000000000000: nat)" > /dev/null
    udfx canister call $token1 approve "(principal \"$poolId\", 1000000000000: nat)" > /dev/null

    section_header "Mode: new pools start in WithdrawOnly"
    expectMode "new pool default" "WithdrawOnly"

    section_header "Mode: WithdrawOnly blocks a regular user (ingress)"
    r=`udfx canister call $poolId deposit "(record { token = \"$token0\"; amount = 10000000000: nat; fee = 0: nat; })" 2>&1`
    expectBlocked "user deposit" "$r"
    r=`udfx canister call $poolId depositFrom "(record { token = \"$token0\"; amount = 10000000000: nat; fee = 0: nat; })" 2>&1`
    expectBlocked "user depositFrom" "$r"
    r=`udfx canister call $poolId mint "(record { token0 = \"$token0\"; token1 = \"$token1\"; fee = 10000: nat; tickLower = -23000: int; tickUpper = 46000: int; amount0Desired = \"1000\"; amount1Desired = \"1000\"; })" 2>&1`
    expectBlocked "user mint" "$r"
    r=`udfx canister call $poolId swap "(record { zeroForOne = true; amountIn = \"1000\"; amountOutMinimum = \"0\"; })" 2>&1`
    expectBlocked "user swap" "$r"
    r=`udfx canister call $poolId depositFromAndSwap "(record { zeroForOne = true; amountIn = \"1000\"; amountOutMinimum = \"0\"; tokenInFee = 0: nat; tokenOutFee = 0: nat; })" 2>&1`
    expectBlocked "user depositFromAndSwap" "$r"
    r=`udfx canister call $poolId depositAndSwap "(record { zeroForOne = true; amountIn = \"1000\"; amountOutMinimum = \"0\"; tokenInFee = 0: nat; tokenOutFee = 0: nat; })" 2>&1`
    expectBlocked "user depositAndSwap" "$r"
    r=`udfx canister call --query $poolId quote "(record { zeroForOne = true; amountIn = \"1000\"; amountOutMinimum = \"0\"; })" 2>&1`
    expectModeErr "user quote" "$r"
    r=`udfx canister call $poolId setMode "(variant { Normal })" 2>&1`
    expectBlocked "user setMode" "$r"
    expectMode "mode unchanged after user setMode" "WithdrawOnly"
    r=`dfx canister call --query $poolId getUserUnusedBalance "(principal \"$USER_PRINCIPAL\")"`
    if echo "$r" | grep -qE "balance0 = 0 : nat" && echo "$r" | grep -qE "balance1 = 0 : nat"; then pass "blocked depositFrom credited nothing"; else fail "user balance changed: $r"; fi

    section_header "Mode: WithdrawOnly blocks a non-privileged canister (inter-canister, bypasses inspect)"
    r=`dfx canister call PoolProxy swap "(principal \"$poolId\", record { zeroForOne = true; amountIn = \"1000\"; amountOutMinimum = \"0\"; })" 2>&1`
    expectModeErr "proxy swap" "$r"
    r=`dfx canister call PoolProxy mint "(principal \"$poolId\", record { token0 = \"$token0\"; token1 = \"$token1\"; fee = 10000: nat; tickLower = -23000: int; tickUpper = 46000: int; amount0Desired = \"1000\"; amount1Desired = \"1000\"; })" 2>&1`
    expectModeErr "proxy mint" "$r"
    r=`dfx canister call PoolProxy depositFrom "(principal \"$poolId\", record { token = \"$token0\"; amount = 1000: nat; fee = 0: nat; })" 2>&1`
    expectModeErr "proxy depositFrom" "$r"
    r=`dfx canister call PoolProxy depositAndSwap "(principal \"$poolId\", record { zeroForOne = true; amountIn = \"1000\"; amountOutMinimum = \"0\"; tokenInFee = 0: nat; tokenOutFee = 0: nat; })" 2>&1`
    expectModeErr "proxy depositAndSwap" "$r"
    r=`dfx canister call PoolProxy depositFromAndSwap "(principal \"$poolId\", record { zeroForOne = true; amountIn = \"1000\"; amountOutMinimum = \"0\"; tokenInFee = 0: nat; tokenOutFee = 0: nat; })" 2>&1`
    expectModeErr "proxy depositFromAndSwap" "$r"
    r=`dfx canister call PoolProxy increaseLiquidity "(principal \"$poolId\", record { positionId = 1: nat; amount0Desired = \"1000\"; amount1Desired = \"1000\"; })" 2>&1`
    expectModeErr "proxy increaseLiquidity" "$r"
    r=`dfx canister call PoolProxy addLimitOrder "(principal \"$poolId\", record { positionId = 1: nat; tickLimit = 0: int; })" 2>&1`
    expectModeErr "proxy addLimitOrder" "$r"

    section_header "Mode: privileged callers bypass WithdrawOnly"
    deposit $token0 100000000000
    deposit $token1 100000000000
    r=`dfx canister call $poolId mint "(record { token0 = \"$token0\"; token1 = \"$token1\"; fee = 10000: nat; tickLower = -23000: int; tickUpper = 46000: int; amount0Desired = \"100000000000\"; amount1Desired = \"100000000000\"; })" 2>&1`
    expectOk "controller mint in WithdrawOnly" "$r"

    section_header "Mode: Normal lets the user open positions, add a limit order and swap"
    dfx canister call $poolId setMode "(variant { Normal })" > /dev/null
    expectMode "admin setMode Normal" "Normal"
    r=`udfx canister call $poolId depositFrom "(record { token = \"$token0\"; amount = 20000000000: nat; fee = 0: nat; })" 2>&1`
    expectOk "user depositFrom token0" "$r"
    r=`udfx canister call $poolId depositFrom "(record { token = \"$token1\"; amount = 200000000000: nat; fee = 0: nat; })" 2>&1`
    expectOk "user depositFrom token1" "$r"
    r=`udfx canister call $poolId mint "(record { token0 = \"$token0\"; token1 = \"$token1\"; fee = 10000: nat; tickLower = -23000: int; tickUpper = 46000: int; amount0Desired = \"10000000000\"; amount1Desired = \"100000000000\"; })" 2>&1`
    expectOk "user mint in-range position" "$r"
    posA=`natResult "$r"`
    r=`udfx canister call $poolId mint "(record { token0 = \"$token0\"; token1 = \"$token1\"; fee = 10000: nat; tickLower = 25000: int; tickUpper = 25200: int; amount0Desired = \"1000000000\"; amount1Desired = \"0\"; })" 2>&1`
    expectOk "user mint out-of-range position" "$r"
    posB=`natResult "$r"`
    r=`udfx canister call $poolId addLimitOrder "(record { positionId = $posB: nat; tickLimit = 25200: int; })" 2>&1`
    expectOk "user addLimitOrder on position $posB" "$r"
    r=`udfx canister call $poolId swap "(record { zeroForOne = true; amountIn = \"100000000\"; amountOutMinimum = \"0\"; })" 2>&1`
    out=`natResult "$r"`
    if [ -n "$out" ] && [ "$out" != "0" ]; then pass "user swap in Normal (output=$out)"; else fail "user swap in Normal: $r"; fi

    section_header "Mode: back to WithdrawOnly — the user can still fully exit"
    dfx canister call $poolId setMode "(variant { WithdrawOnly })" > /dev/null
    expectMode "admin setMode WithdrawOnly" "WithdrawOnly"
    r=`udfx canister call $poolId swap "(record { zeroForOne = true; amountIn = \"100000000\"; amountOutMinimum = \"0\"; })" 2>&1`
    expectBlocked "user swap with balance" "$r"
    r=`udfx canister call $poolId increaseLiquidity "(record { positionId = $posA: nat; amount0Desired = \"1000\"; amount1Desired = \"1000\"; })" 2>&1`
    expectBlocked "user increaseLiquidity" "$r"
    r=`udfx canister call $poolId addLimitOrder "(record { positionId = $posA: nat; tickLimit = 0: int; })" 2>&1`
    expectBlocked "user addLimitOrder" "$r"
    r=`udfx canister call $poolId approvePosition "(principal \"$MINTER_PRINCIPAL\", $posA: nat)" 2>&1`
    expectOk "user approvePosition still allowed" "$r"

    w0Before=`dfx canister call --query $token0 balanceOf "(principal \"$USER_PRINCIPAL\")" | grep -oE '[0-9_]+' | head -1 | tr -d '_'`
    w1Before=`dfx canister call --query $token1 balanceOf "(principal \"$USER_PRINCIPAL\")" | grep -oE '[0-9_]+' | head -1 | tr -d '_'`
    r=`udfx canister call $poolId removeLimitOrder "($posB: nat)" 2>&1`
    expectOk "user removeLimitOrder" "$r"
    r=`udfx canister call $poolId claim "(record { positionId = $posA: nat; })" 2>&1`
    expectOk "user claim" "$r"
    posInfo=`dfx canister call --query $poolId getUserPosition "($posA: nat)"`
    liqA=`metaField liquidity "$posInfo"`
    r=`udfx canister call $poolId decreaseLiquidity "(record { positionId = $posA: nat; liquidity = \"$liqA\"; })" 2>&1`
    expectOk "user decreaseLiquidity (liquidity=$liqA)" "$r"
    sleep 15
    r=`dfx canister call --query $poolId getUserUnusedBalance "(principal \"$USER_PRINCIPAL\")"`
    ub0=$(echo "$r" | sed -n 's/.*balance0 = \([0-9_]*\) : nat.*/\1/p' | tr -d '_')
    ub1=$(echo "$r" | sed -n 's/.*balance1 = \([0-9_]*\) : nat.*/\1/p' | tr -d '_')
    echo "  user unused before withdraw: balance0=$ub0 balance1=$ub1"
    if [ -n "$ub0" ] && [ "$ub0" != "0" ]; then
        r=`udfx canister call $poolId withdraw "(record { token = \"$token0\"; fee = 0: nat; amount = $ub0: nat; })" 2>&1`
        expectOk "user withdraw token0" "$r"
    else fail "expected leftover token0 balance to withdraw, got: $ub0"; fi
    if [ -n "$ub1" ] && [ "$ub1" != "0" ]; then
        r=`udfx canister call $poolId withdraw "(record { token = \"$token1\"; fee = 0: nat; amount = $ub1: nat; })" 2>&1`
        expectOk "user withdraw token1" "$r"
    else fail "expected leftover token1 balance to withdraw, got: $ub1"; fi
    sleep 15
    r=`dfx canister call --query $poolId getUserUnusedBalance "(principal \"$USER_PRINCIPAL\")"`
    if echo "$r" | grep -qE "balance0 = 0 : nat" && echo "$r" | grep -qE "balance1 = 0 : nat"; then pass "user unused balance fully withdrawn"; else fail "user still has unused balance: $r"; fi
    r=`dfx canister call --query $poolId getUserPositionsByPrincipal "(principal \"$USER_PRINCIPAL\")"`
    if echo "$r" | grep -qE "ok = vec \{\}"; then pass "user has no positions left"; else fail "user still has positions: $r"; fi
    for q in getUserPosition refreshIncome; do
        r=`dfx canister call --query $poolId $q "($posA: nat)" 2>&1`
        if echo "$r" | grep -q "is closed or does not exist"; then pass "$q on closed position reports closed"; else fail "$q on closed position: $r"; fi
    done
    w0After=`dfx canister call --query $token0 balanceOf "(principal \"$USER_PRINCIPAL\")" | grep -oE '[0-9_]+' | head -1 | tr -d '_'`
    w1After=`dfx canister call --query $token1 balanceOf "(principal \"$USER_PRINCIPAL\")" | grep -oE '[0-9_]+' | head -1 | tr -d '_'`
    echo "  user wallet token0: $w0Before -> $w0After, token1: $w1Before -> $w1After"
    if [ -n "$w0After" ] && [ -n "$w1After" ] && [ "$w0After" -gt "$w0Before" ] && [ "$w1After" -gt "$w1Before" ]; then pass "exit returned both tokens to the user's wallet"; else fail "wallet balances did not increase"; fi

    section_header "Mode: independent of available and persists across upgrade"
    dfx canister call $poolId setMode "(variant { Normal })" > /dev/null
    dfx canister call $poolId setAvailable "(false)" > /dev/null
    dfx canister call $poolId setAvailable "(true)" > /dev/null
    expectMode "setAvailable(false)/(true) leaves mode untouched" "Normal"
    liqBeforeUpgrade=`metaField liquidity "$(dfx canister call --query $poolId metadata)"`
    upgArgs="(record { address = \"$token0\"; standard = \"DIP20\" }, record { address = \"$token1\"; standard = \"DIP20\" }, principal \"$swapFeeReceiverId\", principal \"`dfx canister id TrustedCanisterManager`\", principal \"$positionIndexId\")"
    r=`dfx canister install $poolId --mode upgrade --upgrade-unchanged --wasm .dfx/local/canisters/SwapPool/SwapPool.wasm --argument "$upgArgs" --yes 2>&1`
    rc=$?
    echo "  upgrade (exit $rc): $r"
    if [ "$rc" != "0" ]; then fail "pool upgrade failed, persistence not verified"; rm -rf "$USER_DFX_ROOT"; return; fi
    liqAfterUpgrade=`metaField liquidity "$(dfx canister call --query $poolId metadata)"`
    if [ -n "$liqBeforeUpgrade" ] && [ "$liqBeforeUpgrade" = "$liqAfterUpgrade" ]; then pass "upgrade preserved pool state (liquidity=$liqAfterUpgrade)"; else fail "pool state changed across upgrade: $liqBeforeUpgrade -> $liqAfterUpgrade"; fi
    v=`dfx canister call --query $poolId getVersion 2>&1`
    echo "  version after upgrade: $v"
    expectMode "mode persisted across upgrade (not reset to the WithdrawOnly default)" "Normal"

    rm -rf "$USER_DFX_ROOT"
}

# ================= Zero-output exploit scenarios (DIPA/DIPC pair) =================
function newUserRoot() { mktemp -d; }
function principalOf() { DFX_CONFIG_ROOT="$1" dfx identity get-principal 2>/dev/null | tail -1; }
function walletOf() { dfx canister call --query $1 balanceOf "(principal \"$2\")" | grep -oE '[0-9_]+' | head -1 | tr -d '_'; }
function asUser() { DFX_CONFIG_ROOT="$1" dfx "${@:2}"; }
# Pools start in #WithdrawOnly on the fixed code; these scenarios must test the zero-output fix, not the mode.
function openPool() {
    dfx canister call $poolId setMode "(variant { Normal })" > /dev/null 2>&1
    m=$(dfx canister call --query $poolId getMode 2>&1)
    if echo "$m" | grep -q "WithdrawOnly"; then fail "pool $poolId is still WithdrawOnly; scenario would only test the mode"; fi
}
function sqrtNow() { metaField sqrtPriceX96 "$(dfx canister call --query $poolId metadata)"; }
function feeGrowth0() { dfx canister call --query $poolId getFeeGrowthGlobal | grep -oE 'feeGrowthGlobal0X128 = [0-9_]+' | head -1 | sed -E 's/.*= //' | tr -d '_'; }

function testZeroOutputExploits()
{
    if [[ "$dipAId" < "$dipCId" ]]; then token0="$dipAId"; token1="$dipCId"; else token0="$dipCId"; token1="$dipAId"; fi
    SQRT_PRICE_1="79228162514264337593543950336"
    ATT_ROOT=$(newUserRoot); VIC_ROOT=$(newUserRoot)
    ATT=$(principalOf $ATT_ROOT); VIC=$(principalOf $VIC_ROOT)
    echo "  attacker=$ATT victim=$VIC"
    dfx canister call $token0 transfer "(principal \"$ATT\", 100000000000: nat)" > /dev/null
    dfx canister call $token1 transfer "(principal \"$ATT\", 1000000000000: nat)" > /dev/null
    dfx canister call $token1 transfer "(principal \"$VIC\", 1000000000000: nat)" > /dev/null

    # ---------- 1. Narrow-range theft ----------
    section_header "Exploit 1: narrow-range theft of another user's deposit"
    create_pool $SQRT_PRICE_1 10000
    if [ -z "$poolId" ]; then fail "theft setup: pool was not created"; else
    openPool
    for root in $ATT_ROOT $VIC_ROOT; do
        asUser $root canister call $token0 approve "(principal \"$poolId\", 1000000000000: nat)" > /dev/null
        asUser $root canister call $token1 approve "(principal \"$poolId\", 1000000000000: nat)" > /dev/null
    done
    r=$(asUser $VIC_ROOT canister call $poolId depositFrom "(record { token = \"$token1\"; amount = 1000000000000: nat; fee = 0: nat; })" 2>&1)
    expectOk "victim deposits 1e12 token1" "$r"
    att1Before=$(walletOf $token1 $ATT)
    r=$(asUser $ATT_ROOT canister call $poolId depositFrom "(record { token = \"$token1\"; amount = 1000000000000: nat; fee = 0: nat; })" 2>&1)
    expectOk "attacker deposits 1e12 token1 (only to pass the balance check)" "$r"
    r=$(asUser $ATT_ROOT canister call $poolId depositFrom "(record { token = \"$token0\"; amount = 10: nat; fee = 0: nat; })" 2>&1)
    expectOk "attacker deposits 10 token0" "$r"
    sqrtBefore=$(sqrtNow)
    r=$(asUser $ATT_ROOT canister call $poolId mint "(record { token0 = \"$token0\"; token1 = \"$token1\"; fee = 10000: nat; tickLower = 322400: int; tickUpper = 322600: int; amount0Desired = \"1\"; amount1Desired = \"0\"; })" 2>&1)
    expectOk "attacker mints a 1-unit position far above the price" "$r"
    pos=$(natResult "$r")
    r=$(asUser $ATT_ROOT canister call $poolId swap "(record { zeroForOne = false; amountIn = \"1000000000000\"; amountOutMinimum = \"0\"; })" 2>&1)
    echo "  manipulation swap: $r"
    if echo "$r" | grep -q "Swap output is zero"; then pass "manipulation swap rejected (zero output)"; else fail "manipulation swap was NOT rejected: $r"; fi
    sqrtAfter=$(sqrtNow)
    if [ "$sqrtBefore" = "$sqrtAfter" ]; then pass "price unchanged by the rejected swap"; else fail "price moved: $sqrtBefore -> $sqrtAfter"; fi
    liq=$(metaField liquidity "$(dfx canister call --query $poolId getUserPosition "($pos: nat)")")
    r=$(asUser $ATT_ROOT canister call $poolId decreaseLiquidity "(record { positionId = $pos: nat; liquidity = \"$liq\"; })" 2>&1)
    a1=$(echo "$r" | grep -oE 'amount1 = [0-9_]+' | head -1 | sed -E 's/.*= //' | tr -d '_')
    echo "  attacker burn amount1=$a1"
    if [ "$a1" = "0" ]; then pass "burning the position pays the attacker no token1"; else fail "attacker extracted $a1 token1 from a position that cost 1 token0"; fi
    sleep 10
    ub=$(dfx canister call --query $poolId getUserUnusedBalance "(principal \"$ATT\")" | tr -d '_')
    for tokField in "balance0 $token0" "balance1 $token1"; do
        set -- $tokField
        amt=$(echo "$ub" | sed -n "s/.*$1 = \([0-9]*\) : nat.*/\1/p")
        if [ -n "$amt" ] && [ "$amt" != "0" ]; then asUser $ATT_ROOT canister call $poolId withdraw "(record { token = \"$2\"; fee = 0: nat; amount = $amt: nat; })" > /dev/null 2>&1; fi
    done
    sleep 10
    r=$(asUser $VIC_ROOT canister call $poolId withdraw "(record { token = \"$token1\"; fee = 0: nat; amount = 1000000000000: nat; })" 2>&1)
    expectOk "victim withdraws its full 1e12 deposit" "$r"
    sleep 10
    att1After=$(walletOf $token1 $ATT)
    echo "  attacker token1 wallet: $att1Before -> $att1After"
    if [ -n "$att1After" ] && [ "$att1After" -le "$att1Before" ]; then pass "attacker made no token1 profit"; else fail "attacker token1 profit: $att1Before -> $att1After"; fi
    rm -rf "$ATT_ROOT" "$VIC_ROOT"
    fi

    # ---------- 2. depositFromAndSwap with zero output ----------
    section_header "Exploit 2: depositFromAndSwap that would output zero"
    ATT_ROOT=$(newUserRoot); ATT=$(principalOf $ATT_ROOT)
    dfx canister call $token0 transfer "(principal \"$ATT\", 1000000000: nat)" > /dev/null
    w0=$(walletOf $token0 $ATT)
    create_pool $SQRT_PRICE_1 500
    if [ -z "$poolId" ]; then fail "one-step setup: pool was not created"; else
    openPool
    asUser $ATT_ROOT canister call $token0 approve "(principal \"$poolId\", 1000000000000: nat)" > /dev/null
    sqrtBefore=$(sqrtNow)
    r=$(asUser $ATT_ROOT canister call $poolId depositFromAndSwap "(record { zeroForOne = true; amountIn = \"1000000000\"; amountOutMinimum = \"0\"; tokenInFee = 0: nat; tokenOutFee = 0: nat; })" 2>&1)
    echo "  depositFromAndSwap: $r"
    if echo "$r" | grep -q "Swap output is zero"; then pass "depositFromAndSwap rejected (zero output)"; else fail "depositFromAndSwap was NOT rejected: $r"; fi
    if [ "$(sqrtNow)" = "$sqrtBefore" ]; then pass "price unchanged"; else fail "price moved: $sqrtBefore -> $(sqrtNow)"; fi
    sleep 15
    w1=$(walletOf $token0 $ATT)
    echo "  attacker token0 wallet: $w0 -> $w1"
    if [ "$w0" = "$w1" ]; then pass "deposited tokens were refunded in full"; else fail "wallet not restored: $w0 -> $w1"; fi
    rm -rf "$ATT_ROOT"
    fi

    # ---------- 3. Fee recorded without anyone paying ----------
    section_header "Exploit 3: a 1-unit swap records a fee without charging the caller"
    create_pool $SQRT_PRICE_1 3000
    if [ -z "$poolId" ]; then fail "fee setup: pool was not created"; else
    openPool
    dfx canister call $poolId depositFrom "(record { token = \"$token0\"; amount = 100000000000: nat; fee = 0: nat; })" > /dev/null
    dfx canister call $poolId depositFrom "(record { token = \"$token1\"; amount = 100000000000: nat; fee = 0: nat; })" > /dev/null
    r=$(dfx canister call $poolId mint "(record { token0 = \"$token0\"; token1 = \"$token1\"; fee = 3000: nat; tickLower = -6000: int; tickUpper = 6000: int; amount0Desired = \"100000000000\"; amount1Desired = \"100000000000\"; })" 2>&1)
    expectOk "seed in-range liquidity" "$r"
    ATT_ROOT=$(newUserRoot); ATT=$(principalOf $ATT_ROOT)
    dfx canister call $token0 transfer "(principal \"$ATT\", 10: nat)" > /dev/null
    asUser $ATT_ROOT canister call $token0 approve "(principal \"$poolId\", 1000000000000: nat)" > /dev/null
    asUser $ATT_ROOT canister call $poolId depositFrom "(record { token = \"$token0\"; amount = 10: nat; fee = 0: nat; })" > /dev/null
    growthBefore=$(feeGrowth0)
    r=$(asUser $ATT_ROOT canister call $poolId swap "(record { zeroForOne = true; amountIn = \"1\"; amountOutMinimum = \"0\"; })" 2>&1)
    echo "  1-unit swap: $r"
    growthAfter=$(feeGrowth0)
    echo "  feeGrowthGlobal0: $growthBefore -> $growthAfter"
    if echo "$r" | grep -q "Swap output is zero"; then pass "1-unit zero-output swap rejected"; else fail "1-unit swap was NOT rejected: $r"; fi
    if [ "$growthBefore" = "$growthAfter" ]; then pass "no fee was recorded for a swap nobody paid for"; else fail "fee growth increased without payment: $growthBefore -> $growthAfter"; fi
    rm -rf "$ATT_ROOT"
    fi
}

# ================= Factory: pool creation switch =================
function passcodeBalance() { dfx canister call --query PasscodeManager balanceOf "(principal \"$MINTER_PRINCIPAL\")" | grep -oE '[0-9_]+' | head -1 | tr -d '_'; }
function testCreatePoolSwitch()
{
    section_header "Factory: pool creation switch"
    r=`dfx canister call --query SwapFactory getCreatePoolEnabled 2>&1`
    if echo "$r" | grep -q "true"; then pass "creation enabled by setup"; else fail "creation not enabled after setup: $r"; fi

    # Buy a passcode while enabled, so we can check it is still refundable after disabling.
    dfx canister call ICRC2 icrc2_approve "(record{amount=1000000000000;created_at_time=null;expected_allowance=null;expires_at=null;fee=null;from_subaccount=null;memo=null;spender=record {owner= principal \"$(dfx canister id PasscodeManager)\";subaccount=null;}})" > /dev/null
    dfx canister call PasscodeManager depositFrom "(record {amount=200000000;fee=0;})" > /dev/null
    balStart=`passcodeBalance`
    r=`dfx canister call PasscodeManager requestPasscode "(principal \"$dipBId\", principal \"$dipCId\", 3000)" 2>&1`
    expectOk "passcode bought while creation is enabled" "$r"

    dfx canister call SwapFactory setCreatePoolEnabled "(false)" > /dev/null
    r=`dfx canister call --query SwapFactory getCreatePoolEnabled 2>&1`
    if echo "$r" | grep -q "false"; then pass "admin disabled creation"; else fail "creation still enabled: $r"; fi

    balBefore=`passcodeBalance`
    r=`dfx canister call PasscodeManager requestPasscode "(principal \"$dipBId\", principal \"$dipCId\", 500)" 2>&1`
    if echo "$r" | grep -q "Pool creation is disabled"; then pass "new passcode refused while disabled"; else fail "passcode not refused: $r"; fi
    balAfter=`passcodeBalance`
    if [ -n "$balAfter" ] && [ "$balAfter" = "$balBefore" ]; then pass "refused passcode price refunded ($balAfter)"; else fail "passcode price not refunded: $balBefore -> $balAfter"; fi

    r=`dfx canister call SwapFactory createPool "(record {subnet = opt \"mainnet\"; token0 = record {address = \"$dipBId\"; standard = \"DIP20\";}; token1 = record {address = \"$dipCId\"; standard = \"DIP20\";}; fee = 3000; sqrtPriceX96 = \"79228162514264337593543950336\"})" 2>&1`
    expectBlocked "createPool while disabled" "$r"

    r=`dfx canister call PasscodeManager destoryPasscode "(principal \"$dipBId\", principal \"$dipCId\", 3000)" 2>&1`
    expectOk "existing passcode can still be destroyed" "$r"
    balEnd=`passcodeBalance`
    if [ -n "$balEnd" ] && [ "$balEnd" = "$balStart" ]; then pass "destroyed passcode refunded ($balEnd)"; else fail "destroyed passcode not refunded: $balStart -> $balEnd"; fi

    OUTSIDER_ROOT=`mktemp -d`
    r=`DFX_CONFIG_ROOT="$OUTSIDER_ROOT" dfx canister call SwapFactory setCreatePoolEnabled "(true)" 2>&1`
    expectBlocked "non-admin setCreatePoolEnabled" "$r"
    rm -rf "$OUTSIDER_ROOT"

    dfx canister call SwapFactory setCreatePoolEnabled "(true)" > /dev/null
    r=`dfx canister call --query SwapFactory getCreatePoolEnabled 2>&1`
    if echo "$r" | grep -q "true"; then pass "admin re-enabled creation"; else fail "creation not re-enabled: $r"; fi
}

# ================= Blacklist =================
# Blacklisted ingress is refused by `inspect`; blacklisted inter-canister callers trap on the assert in
# _assertAccessible; calls that move a blacklisted principal's funds on its behalf return a "blacklisted" error.
function expectRefused() { if echo "$2" | grep -qiE "inspect_message explicitly refused|assertion failed|blacklisted"; then pass "$1 blocked"; else fail "$1 NOT blocked: $2"; fi; }
function expectBlacklistErr() { if echo "$2" | grep -qi "blacklisted"; then pass "$1 returns blacklisted error"; else fail "$1: expected blacklisted error, got: $2"; fi; }
function positionLiquidity() { metaField liquidity "$(dfx canister call --query $poolId getUserPosition "($1: nat)" 2>&1)"; }
function queueSize() { dfx canister call --query $poolId getWithdrawQueueInfo | grep -oE 'queueSize = [0-9_]+' | sed -E 's/.*= //' | tr -d '_'; }
function waitQueueEmpty() {
    for i in $(seq 1 60); do
        if [ "$(queueSize)" = "0" ]; then return 0; fi
        sleep 2
    done
    return 1
}

function testBlacklist()
{
    if [[ "$dipBId" < "$dipCId" ]]; then token0="$dipBId"; token1="$dipCId"; else token0="$dipCId"; token1="$dipBId"; fi
    create_pool 79228162514264337593543950336 10000
    if [ -z "$poolId" ]; then fail "blacklist setup: pool was not created"; return; fi
    openPool
    dfx canister call $poolId stopJobs "(vec {\"SyncTrxsJob\";})" > /dev/null
    proxyId=`dfx canister id PoolProxy`

    BL_ROOT=$(newUserRoot)
    BL=$(principalOf $BL_ROOT)
    echo "  user=$BL minter=$MINTER_PRINCIPAL"
    if [ -z "$BL" ] || [ "$BL" = "$MINTER_PRINCIPAL" ]; then fail "blacklist setup: no separate user identity"; return; fi
    dfx canister call $token0 transfer "(principal \"$BL\", 100000000000: nat)" > /dev/null
    dfx canister call $token1 transfer "(principal \"$BL\", 100000000000: nat)" > /dev/null
    asUser $BL_ROOT canister call $token0 approve "(principal \"$poolId\", 100000000000: nat)" > /dev/null
    asUser $BL_ROOT canister call $token1 approve "(principal \"$poolId\", 100000000000: nat)" > /dev/null

    section_header "Blacklist: user opens positions, a limit order and an approval"
    r=$(asUser $BL_ROOT canister call $poolId depositFrom "(record { token = \"$token0\"; amount = 30000000000: nat; fee = 0: nat; })" 2>&1)
    expectOk "user depositFrom token0" "$r"
    r=$(asUser $BL_ROOT canister call $poolId depositFrom "(record { token = \"$token1\"; amount = 30000000000: nat; fee = 0: nat; })" 2>&1)
    expectOk "user depositFrom token1" "$r"
    r=$(asUser $BL_ROOT canister call $poolId mint "(record { token0 = \"$token0\"; token1 = \"$token1\"; fee = 10000: nat; tickLower = -2000: int; tickUpper = 2000: int; amount0Desired = \"10000000000\"; amount1Desired = \"10000000000\"; })" 2>&1)
    expectOk "user mint in-range position" "$r"
    posA=$(natResult "$r")
    r=$(asUser $BL_ROOT canister call $poolId mint "(record { token0 = \"$token0\"; token1 = \"$token1\"; fee = 10000: nat; tickLower = 200: int; tickUpper = 400: int; amount0Desired = \"1000000000\"; amount1Desired = \"0\"; })" 2>&1)
    expectOk "user mint out-of-range position" "$r"
    posB=$(natResult "$r")
    r=$(asUser $BL_ROOT canister call $poolId addLimitOrder "(record { positionId = $posB: nat; tickLimit = 400: int; })" 2>&1)
    expectOk "user addLimitOrder on position $posB" "$r"
    r=$(asUser $BL_ROOT canister call $poolId approvePosition "(principal \"$MINTER_PRINCIPAL\", $posA: nat)" 2>&1)
    expectOk "user approves minter on position $posA" "$r"
    deposit $token0 10000000000
    deposit $token1 10000000000
    r=$(dfx canister call $poolId mint "(record { token0 = \"$token0\"; token1 = \"$token1\"; fee = 10000: nat; tickLower = -2000: int; tickUpper = 2000: int; amount0Desired = \"1000000000\"; amount1Desired = \"1000000000\"; })" 2>&1)
    expectOk "minter mint own position" "$r"
    posM=$(natResult "$r")

    section_header "Blacklist: a withdraw queued before blacklisting is held"
    # Flood the queue so the user's withdraw is still pending when the blacklist lands.
    for i in $(seq 1 40); do
        dfx canister call $poolId withdraw "(record { token = \"$token0\"; fee = 0: nat; amount = 10000000: nat; })" > /dev/null 2>&1 &
    done
    wait
    echo "  queue size after flood: $(queueSize)"
    w0Before=$(walletOf $token0 $BL)
    r=$(asUser $BL_ROOT canister call $poolId withdraw "(record { token = \"$token0\"; fee = 0: nat; amount = 5000000000: nat; })" 2>&1)
    expectOk "user withdraw 5e9 token0 (queued)" "$r"
    r=$(dfx canister call $poolId setBlacklist "(vec { principal \"$BL\" }, vec {})" 2>&1)
    expectOk "admin setBlacklist add user" "$r"
    r=$(dfx canister call --query $poolId getBlacklist 2>&1)
    if echo "$r" | grep -q "$BL"; then pass "getBlacklist lists the user"; else fail "getBlacklist: $r"; fi
    if waitQueueEmpty; then pass "withdraw queue drained"; else fail "withdraw queue did not drain: size=$(queueSize)"; fi
    held=$(dfx canister call --query $poolId getHeldWithdraws 2>&1)
    heldTx=$(echo "$held" | tr -d '\n' | grep -oE 'txIndex = [0-9_]+' | head -1 | sed -E 's/.*= //' | tr -d '_')
    if echo "$held" | grep -q "$BL" && [ -n "$heldTx" ]; then pass "user withdraw is held (txIndex=$heldTx)"; else fail "user withdraw not held: $held"; fi
    w0Held=$(walletOf $token0 $BL)
    if [ "$w0Held" = "$w0Before" ]; then pass "held withdraw did not reach the user's wallet ($w0Held)"; else fail "user wallet changed while blacklisted: $w0Before -> $w0Held"; fi
    if [ -n "$heldTx" ]; then
        r=$(dfx canister call $poolId deleteFailedTransaction "($heldTx: nat, true)" 2>&1)
        expectBlacklistErr "admin refund of the held withdraw" "$r"
    fi

    section_header "Blacklist: controllers and admins cannot be blacklisted"
    r=$(dfx canister call $poolId setBlacklist "(vec { principal \"$MINTER_PRINCIPAL\" }, vec {})" 2>&1)
    if echo "$r" | grep -q "Controller cannot be blacklisted"; then pass "setBlacklist rejects a controller"; else fail "setBlacklist accepted a controller: $r"; fi
    adminP=$(dfx canister call --query $poolId getAdmins | grep -oE 'principal "[^"]+"' | head -1 | sed -E 's/principal "(.*)"/\1/')
    r=$(dfx canister call $poolId setBlacklist "(vec { principal \"$adminP\" }, vec {})" 2>&1)
    if echo "$r" | grep -q "Admin cannot be blacklisted"; then pass "setBlacklist rejects an admin ($adminP)"; else fail "setBlacklist accepted an admin: $r"; fi
    r=$(dfx canister call --query $poolId getBlacklist 2>&1)
    if echo "$r" | grep -q "$adminP"; then fail "admin ended up on the blacklist: $r"; else pass "rejected admin not added"; fi

    section_header "Blacklist: every user call is refused (ingress)"
    r=$(asUser $BL_ROOT canister call $poolId depositFrom "(record { token = \"$token0\"; amount = 1000: nat; fee = 0: nat; })" 2>&1); expectRefused "user depositFrom" "$r"
    r=$(asUser $BL_ROOT canister call $poolId deposit "(record { token = \"$token0\"; amount = 1000: nat; fee = 0: nat; })" 2>&1); expectRefused "user deposit" "$r"
    r=$(asUser $BL_ROOT canister call $poolId withdraw "(record { token = \"$token1\"; fee = 0: nat; amount = 1000: nat; })" 2>&1); expectRefused "user withdraw" "$r"
    r=$(asUser $BL_ROOT canister call $poolId withdrawToSubaccount "(record { token = \"$token1\"; fee = 0: nat; amount = 1000: nat; subaccount = blob \"\\00\\00\\00\\00\\00\\00\\00\\00\\00\\00\\00\\00\\00\\00\\00\\00\\00\\00\\00\\00\\00\\00\\00\\00\\00\\00\\00\\00\\00\\00\\00\\01\" })" 2>&1); expectRefused "user withdrawToSubaccount" "$r"
    r=$(asUser $BL_ROOT canister call $poolId swap "(record { zeroForOne = true; amountIn = \"1000\"; amountOutMinimum = \"0\"; })" 2>&1); expectRefused "user swap" "$r"
    r=$(asUser $BL_ROOT canister call $poolId mint "(record { token0 = \"$token0\"; token1 = \"$token1\"; fee = 10000: nat; tickLower = -2000: int; tickUpper = 2000: int; amount0Desired = \"1000\"; amount1Desired = \"1000\"; })" 2>&1); expectRefused "user mint" "$r"
    r=$(asUser $BL_ROOT canister call $poolId decreaseLiquidity "(record { positionId = $posA: nat; liquidity = \"1000\"; })" 2>&1); expectRefused "user decreaseLiquidity" "$r"
    r=$(asUser $BL_ROOT canister call $poolId claim "(record { positionId = $posA: nat; })" 2>&1); expectRefused "user claim" "$r"
    r=$(asUser $BL_ROOT canister call $poolId removeLimitOrder "($posB: nat)" 2>&1); expectRefused "user removeLimitOrder" "$r"
    r=$(asUser $BL_ROOT canister call $poolId approvePosition "(principal \"$MINTER_PRINCIPAL\", $posB: nat)" 2>&1); expectRefused "user approvePosition" "$r"
    r=$(asUser $BL_ROOT canister call $poolId transferPosition "(principal \"$BL\", principal \"$MINTER_PRINCIPAL\", $posA: nat)" 2>&1); expectRefused "user transferPosition" "$r"
    r=$(asUser $BL_ROOT canister call $poolId withdrawMistransferBalance "(record { address = \"$token0\"; standard = \"ICRC1\" })" 2>&1); expectRefused "user withdrawMistransferBalance" "$r"

    section_header "Blacklist: a blacklisted canister is refused (inter-canister, bypasses inspect)"
    r=$(dfx canister call $poolId setBlacklist "(vec { principal \"$proxyId\" }, vec {})" 2>&1)
    expectOk "admin setBlacklist add PoolProxy" "$r"
    r=$(dfx canister call PoolProxy swap "(principal \"$poolId\", record { zeroForOne = true; amountIn = \"1000\"; amountOutMinimum = \"0\"; })" 2>&1)
    expectRefused "proxy swap" "$r"
    r=$(dfx canister call PoolProxy depositFrom "(principal \"$poolId\", record { token = \"$token0\"; amount = 1000: nat; fee = 0: nat; })" 2>&1)
    expectRefused "proxy depositFrom" "$r"
    # A blacklisted principal that is later made admin is no longer treated as blacklisted.
    admins=$(dfx canister call --query $poolId getAdmins | grep -oE 'principal "[^"]+"' | tr '\n' ';')
    dfx canister call $poolId setAdmins "(vec { $admins principal \"$proxyId\" })" > /dev/null
    r=$(dfx canister call PoolProxy depositFrom "(principal \"$poolId\", record { token = \"$token0\"; amount = 1000: nat; fee = 0: nat; })" 2>&1)
    if echo "$r" | grep -qiE "assertion failed|blacklisted"; then fail "blacklisted principal promoted to admin is still blocked: $r"; else pass "promoting a blacklisted principal to admin restores access"; fi
    dfx canister call $poolId setAdmins "(vec { $admins })" > /dev/null
    r=$(dfx canister call PoolProxy swap "(principal \"$poolId\", record { zeroForOne = true; amountIn = \"1000\"; amountOutMinimum = \"0\"; })" 2>&1)
    expectRefused "proxy swap after admin role removed" "$r"
    r=$(dfx canister call $poolId setBlacklist "(vec {}, vec { principal \"$proxyId\" })" 2>&1)
    expectOk "admin setBlacklist remove PoolProxy" "$r"

    section_header "Blacklist: others cannot move the user's assets"
    r=$(dfx canister call $poolId transferPosition "(principal \"$BL\", principal \"$MINTER_PRINCIPAL\", $posA: nat)" 2>&1)
    expectBlacklistErr "approved spender transferPosition from the user" "$r"
    r=$(dfx canister call $poolId transferPosition "(principal \"$MINTER_PRINCIPAL\", principal \"$BL\", $posM: nat)" 2>&1)
    expectBlacklistErr "transferPosition to the user" "$r"
    r=$(dfx canister call $poolId depositAllAndMint "(record { tickLower = -2000: int; tickUpper = 2000: int; amount0Desired = \"1\"; amount1Desired = \"1\"; positionOwner = principal \"$BL\"; fee0 = 0: nat; fee1 = 0: nat; amount0 = 0: nat; amount1 = 0: nat; })" 2>&1)
    expectBlacklistErr "admin depositAllAndMint for the user" "$r"

    section_header "Blacklist: the user's limit order does not execute"
    deposit $token1 6000000000
    r=$(dfx canister call $poolId swap "(record { zeroForOne = false; amountIn = \"6000000000\"; amountOutMinimum = \"0\"; })" 2>&1)
    tickNow=$(metaField tick "$(dfx canister call --query $poolId metadata)")
    if [ -n "$tickNow" ] && [ "$tickNow" -ge 400 ]; then pass "price pushed past the limit (tick=$tickNow)"; else fail "swap did not cross the limit order range: tick=$tickNow $r"; fi
    sleep 10
    liqB=$(positionLiquidity $posB)
    if [ -n "$liqB" ] && [ "$liqB" != "0" ]; then pass "limit order position untouched (liquidity=$liqB)"; else fail "limit order executed for a blacklisted user: liquidity=$liqB"; fi

    section_header "Blacklist: persists across upgrade"
    upgArgs="(record { address = \"$token0\"; standard = \"DIP20\" }, record { address = \"$token1\"; standard = \"DIP20\" }, principal \"$swapFeeReceiverId\", principal \"`dfx canister id TrustedCanisterManager`\", principal \"$positionIndexId\")"
    r=`dfx canister install $poolId --mode upgrade --upgrade-unchanged --wasm .dfx/local/canisters/SwapPool/SwapPool.wasm --argument "$upgArgs" --yes 2>&1`
    if [ "$?" != "0" ]; then fail "pool upgrade failed: $r"; fi
    r=$(dfx canister call --query $poolId getBlacklist 2>&1)
    if echo "$r" | grep -q "$BL"; then pass "blacklist survived upgrade"; else fail "blacklist lost on upgrade: $r"; fi
    r=$(dfx canister call --query $poolId getHeldWithdraws 2>&1)
    if echo "$r" | grep -q "$BL"; then pass "held withdraw survived upgrade"; else fail "held withdraw lost on upgrade: $r"; fi

    section_header "Blacklist: removal releases the held withdraw and the limit order"
    r=$(dfx canister call $poolId setBlacklist "(vec {}, vec { principal \"$BL\" })" 2>&1)
    expectOk "admin setBlacklist remove user" "$r"
    sleep 15
    waitQueueEmpty
    r=$(dfx canister call --query $poolId getHeldWithdraws 2>&1)
    if echo "$r" | grep -q "$BL"; then fail "withdraw still held after removal: $r"; else pass "held list cleared"; fi
    w0After=$(walletOf $token0 $BL)
    if [ -n "$w0After" ] && [ "$w0After" -ge $((w0Before + 5000000000)) ]; then pass "released withdraw reached the wallet ($w0Before -> $w0After)"; else fail "released withdraw not received: $w0Before -> $w0After"; fi
    liqB=$(positionLiquidity $posB)
    if [ -z "$liqB" ] || [ "$liqB" = "0" ]; then pass "limit order executed after removal"; else fail "limit order still pending after removal: liquidity=$liqB"; fi
    r=$(asUser $BL_ROOT canister call $poolId claim "(record { positionId = $posA: nat; })" 2>&1)
    expectOk "user can claim again" "$r"
}

testCreatePoolSwitch
# Set SKIP_REGRESSION=1 to skip the 26-step accuracy suite, SKIP_MODE=1 to skip the withdraw-only suite.
if [ "${SKIP_REGRESSION:-0}" != "1" ]; then testMintSwap; fi
if [ "${SKIP_MODE:-0}" != "1" ]; then
testZeroOutputSwapRejected
    testWithdrawOnlyMode
fi
testZeroOutputExploits
# Set SKIP_BLACKLIST=1 to skip the blacklist suite.
if [ "${SKIP_BLACKLIST:-0}" != "1" ]; then testBlacklist; fi

summary

dfx stop
mv dfx.json.bak dfx.json
