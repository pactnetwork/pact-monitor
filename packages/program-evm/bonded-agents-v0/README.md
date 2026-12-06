# bonded-agents-v0

First contracts for Pact Pivot A (bonded AI agents). An agent builder writes a mandate onchain, locks a USDC bond against it, and the agent's trades are checked against that mandate. When a trade breaks the mandate, part of the bond becomes claimable by the user whose funds were traded.

This is v0. It is not audited and not deployed anywhere, including testnets.

## What is here

**Table 1. Contracts**

| Contract | What it does |
|---|---|
| `AgentMandateRegistry` | Builder registers an agent with an executor address, an asset allowlist (1 to 32 tokens), a max loss per trade and a max slippage per trade, both in basis points (1 to 10,000). A mandate can't be edited after registration. No admin. |
| `BondVault` | One USDC bond per agent. Only the builder deposits and withdraws. Withdrawals wait behind a timelock (at least 1 day, set at deploy) and stay slashable while they wait. Breach payouts go into per-user balances that users pull with `claim()`. |
| `TradeChecker` | The agent's executor submits each trade. The checker flags breaches, blocks replayed trade refs and slashes the bond to the affected user. `evaluate()` is a pure function, so anyone can recompute a verdict. |

**Breach rules.** Each rule is strict: a value exactly at the limit is not a breach.

- **Asset:** `assetIn` or `assetOut` is not in the allowlist.
- **Slippage:** `(quotedAmountOut - amountOut) / quotedAmountOut` is above `maxSlippageBps`.
- **Loss:** `(valueInUsdc - valueOutUsdc) / valueInUsdc` is above `maxLossBps`.

**Payout per breaching trade.** The user gets the largest of these, never the sum, capped by the live bond:

- Asset breach: `valueInUsdc`.
- Slippage breach: the shortfall against the quote, priced at the trade's input value.
- Loss breach: `valueInUsdc - valueOutUsdc`.

## What is checked onchain and what is trusted

This is the most important part of v0.

**Checked by the contracts:**

- The mandate used for a check is the immutable one in the registry.
- Only the executor named in the mandate can submit trades. The builder can't, and Pact can't.
- A trade ref can be used once per agent, so the same trade can't be slashed twice.
- The breach rules and payout math are public and deterministic.
- The vault always holds exactly the live bonds plus what users are owed (stateful invariant test).
- Only the checker can slash. The checker address is set once and can't change. The admin can pause deposits only. It can't slash, move bonds, or block withdrawals and claims.

**Trusted in v0:**

- **The executor reports every trade field.** If it lies, or skips a trade, no breach is recorded. If the executor is the builder's own wallet, the check is self-reported and proves little.
- **Prices.** `quotedAmountOut`, `valueInUsdc` and `valueOutUsdc` come from the executor. There is no oracle or TWAP yet. So the slippage and loss checks depend on reported values. The asset check depends only on the token addresses, which an adapter contract could read from the swap itself.
- **Who the user is.** `user` is reported by the executor. Nothing links it to a deposit or a vault share yet.

The intended next step closes most of this: the executor becomes an adapter contract that runs the swap itself and measures amounts from token balance changes in the same transaction. Prices would come from an oracle. That adapter is not written yet.

## Known limits

- **No audit.** Do not put real funds in these contracts.
- **No deployment.** Nothing is deployed on any network, testnet or mainnet.
- **Per-trade limits only.** Max loss is checked per trade, not as drawdown across trades. A series of small losses each under the limit is not a breach.
- **Withdraw timing.** A breach reported after the builder's withdrawal executes can't reach the withdrawn funds. The timelock is the only protection.
- **Single bond token.** USDC with 6 decimals is assumed. Fee-on-transfer tokens are not supported.
- **Robinhood Chain is not covered.** Nothing here targets Robinhood Chain or USDG. Only generic EVM code and tests exist.
- **No offchain parts.** There is no indexer, SDK or UI for these contracts yet.

## Next steps

1. Write a swap adapter contract that acts as the executor and measures trade amounts onchain.
2. Add a price source (oracle or TWAP) for the slippage and loss checks, and decide how to handle a stale or missing price.
3. Add drawdown tracking across trades as a second loss rule.
4. Link `user` to real deposits, for example vault shares the agent manages.
5. Get an external audit before any deployment beyond a testnet.

## Build and test

The package reuses the OpenZeppelin (5.6.1) and forge-std submodules pinned for the sibling `protocol-evm-v1` package. It adds no new submodules. Compiler settings match that package: solc 0.8.30, `evm_version = "prague"`.

```bash
# from the repo root, once
git submodule update --init \
  packages/program-evm/protocol-evm-v1/lib/forge-std \
  packages/program-evm/protocol-evm-v1/lib/openzeppelin-contracts

cd packages/program-evm/bonded-agents-v0
forge fmt --check
forge build
forge test
```

`forge coverage` doesn't resolve the sibling `lib/` path in this layout. To measure coverage, copy `src/`, `test/` and `foundry.toml` next to a local `lib/` and point the remappings at it.
