/** What each contract error means, in plain words, by the error's name. */
const MEANINGS: Record<string, string> = {
  // Hook
  OnlyThroughCreatePool: "A Charter pool can be initialized only by the hook's own createPool.",
  OnlyVault: "Only the Charter vault may add liquidity to a Charter pool.",
  SwapHalted: "The pool's policy halted this swap.",
  AlreadyRegistered: "This pool is already registered. Its terms have no setter.",
  InvalidConfig: "The pool's terms are outside what the hook accepts.",
  // Oracle
  OnlyRelayer: "Only the oracle's relayer may post a price.",
  NoReference: "The oracle has never been given a price for this pool.",
  ReferenceUnavailable: "The oracle has no price for the pool, or does not know the market's status.",
  ReferenceStale: "The market is open and the oracle price is older than the pool allows. A fresh price clears it.",
  // Vault
  PoolNotRegistered: "A strategy can be opened only on a pool created through the Charter hook.",
  InvalidCharter: "The charter breaks one of the limits every charter is held to.",
  BountyAboveLimit:
    "The bounty, paid on every rebalance the charter allows in an epoch, is more than the pool permits.",
  UnknownStrategy: "No strategy has this id.",
  OnlyCreatorOrCurator: "Only the account that opened the strategy, or its curator, makes the first deposit.",
  AlreadySeeded: "The strategy has had its first deposit.",
  NotSeeded: "The strategy has had no first deposit yet.",
  DepositTooSmall: "A first deposit must be worth at least one whole quote token.",
  CapacityExceeded: "The deposit would take the strategy over the capacity its record has earned.",
  SafeModeActive: "The strategy is in safe mode: directives and deposits stop, withdrawals do not.",
  ZeroShares: "The number of shares must be more than zero.",
  ZeroAddress: "The recipient cannot be the zero address.",
  SlippageExceeded: "The amounts moved past the limits set for this transaction.",
  OnlyCurator: "The caller is not the strategy's curator.",
  // Directives
  CharterMismatch: "The directive was signed under a charter the strategy no longer has.",
  InvalidSignature: "The signature is not the curator's for this directive.",
  NonceMismatch: "The directive's nonce is not the strategy's current one: it was used, voided or is early.",
  NotYetValid: "The directive's valid-after time has not come.",
  DirectiveExpired: "The directive's deadline has passed.",
  RebalanceLimitReached: "The charter's rebalances for this epoch are used up.",
  RebalanceTooSoon: "The charter's minimum gap since the last rebalance has not passed.",
  SpotDeviationExceeded: "The pool price is further from the oracle price than the charter tolerates.",
  TriggerNotMet: "The oracle price is outside the directive's trigger band.",
  TooManyRanges: "The directive names more ranges than the charter allows.",
  RangeMisaligned: "A range edge is not a multiple of the pool's tick spacing.",
  RangeWidthOutOfBounds: "A range is narrower or wider than the charter allows, or its edges are out of order.",
  RangeTooFar: "A range lies further from the oracle price than the charter allows.",
  BudgetExceeded: "The ranges budget more than all of one token.",
  PolicyRejected: "The pool's policy does not accept these ranges in the current regime.",
  // Epochs
  EpochNotElapsed: "The current epoch has not run its full length yet.",
  MarkNotAllowed: "The pool's policy does not allow a mark against the current oracle price.",
  // v4 and tokens
  PriceLimitAlreadyExceeded: "The pool is already at or past the price limit of this swap.",
  Panic: "An amount went out of range. Most often the account does not hold enough of a token.",
};

/** Matches each error name in a decoded failure such as `Hook callback reverted: SwapHalted()`. */
const ERROR_NAME = /([A-Z][A-Za-z0-9]*)\(/g;

/**
 * The plain-words meaning of a decoded failure, or null when the error is not one Charter documents.
 * A hook's revert arrives wrapped by the PoolManager, so the last name in the text is the cause.
 */
export function explainFailure(failure: string): string | null {
  const names = [...failure.matchAll(ERROR_NAME)].map((match) => match[1]);
  const cause = names[names.length - 1];
  return cause === undefined ? null : (MEANINGS[cause] ?? null);
}
