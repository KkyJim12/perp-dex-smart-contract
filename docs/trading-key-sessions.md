# Pyth trading-key sessions

An owner signs a time-limited EIP-712 grant tied to a fresh trading key, chain,
implementation, collateral, PerpDex and PredictionMarketAMM. Only the key signs
a delegation. TradingKeySession7702 stores grant state on its implementation.
Each key can register once. Trades bind the target, calldata hash, native fee,
nonce and deadline. The market consumes the matching execution context once
before using owner funds. Revocation targets the registry even if the key's
delegation changes.

USD-M openings and prediction purchases share a gross USDC budget. Closing or
editing an existing USD-M position consumes no budget. The grant also covers
positions opened outside the session. An exposed session key can cause trading
losses until revoked or expired. Keep grants short and limited. It cannot
authorize approvals, withdrawals, Coin-M actions or options. Revoking a grant
does not revoke token allowances.

## Rollout

1. Verify Prague transaction support, sponsorship limits, and the public and
   relayer RPCs in an isolated environment. Review and audit the registry
   and market changes before using them with real funds.
2. The fresh Pyth deployment script installs a new MockUSDC with permit support,
   the registry and compatible markets. MockUSDC is for testing. For existing
   collateral use the reviewed token address in both market constructors.
   Older immutable markets cannot gain these entry points in place. Preserve
   settlement access for old positions and plan liquidity separately.
3. Before users approve either market, verify the registry bytecode and check
   that both markets return its address from tradingSessionDelegate() and the
   same token from usdc(). When deploying individually, each market owner
   calls setTradingSessionDelegate once. This authority is permanent. The owner
   must select the reviewed implementation before exposing a market to users.
4. Run `npm run db:migrate` in `perp-dex-backend` to apply the
   [trading-key settings migration](../../perp-dex-backend/src/migrations/20261005000001-add-trading-key-session-delegate.js).
   Publish the matching market ABIs, configure the funded backend relayer and
   deploy the API before exposing the new setting. Set tradingSessionDelegateAddress
   to the registry in Pyth network settings. Keep tradingAccount7702Address
   separate for optional owner batches.
5. Test login, allowance, setup, trade, receipt, revocation and expired keys
   on the target test network. Check owner balances and position events.
   A rollback must keep revocation and settlement available. Stop new grants,
   revoke outstanding keys or wait for expiry, and then clear the setting.
   Clearing a setting alone cannot cancel an on-chain grant.

Run the default Foundry tests and the eip7702 profile, then the sibling backend
one-click and frontend relayer suites. The Pyth market size limit applies to the
default deployment profile. Invalid pair size, ratio and leverage settings revert
with InvalidPairConfig().
