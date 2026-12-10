# Receive Liquidity Behavior

This document describes how the receive flow decides whether to show a Lightning invoice, whether Spark or the LDK node creates it, and when it points the user to Manual Setup. Blocktank no longer sells Lightning channels, so Bitkit creates no CJIT invoice or channel order: when the channels cannot take a payment, Spark receives it. When Spark is not ready and the channels cannot take the payment, the Auto and Spending tabs hide and the flow shows Savings only. See [Spark.md](Spark.md#receiving) for Spark's side.

## Who creates the invoice

With Spark ready, `LightningService` creates the invoice on Spark when there is no ready channel, when a fixed amount is above the ready channels' inbound capacity, or, for an invoice without an amount, when inbound capacity is `0` (a Paykit contact invoice: below 1,000,000 sats). The node creates it otherwise. Before the node runs its channels cannot take a payment, so Spark creates the invoice whenever it is ready, and a cached invoice is reused then only if Spark made it since launch.

## Cases

- Opening the Receive sheet:
  - A new Receive sheet session starts from a fresh tab state.
  - If Auto is available, the default tab is Auto.
  - If Auto is unavailable, the default tab is Savings.
  - Temporary receive-session state, such as selected tab and nested navigation, must not survive closing and reopening the Receive sheet.

- Editing from Savings or Auto:
  - Editing sets the amount for the receive request.
  - If the edited amount can be received over Lightning, the regenerated Spending invoice also includes that amount.
  - If the edited amount cannot be received over Lightning, Auto falls back to the Savings tab and shows the onchain QR.

- Editing from a hardware receive tab:
  - Editing sets the amount for the hardware/onchain receive request.
  - Returning from the edit flow preserves the hardware receive tab when the edit originated there.
  - Editing from Savings or Auto while a hardware wallet is available still returns to the source tab, not the hardware tab.

- Spark ready:
  - A Lightning invoice is always available, so Auto is available for any amount and the unified QR includes Lightning.

- Spark not ready, and no ready channel or ready inbound liquidity is `0`:
  - No Lightning invoice is created.
  - The Auto and Spending tabs hide, and a selected Auto or Spending tab moves to Savings.
  - The QR is Savings/onchain only.
  - Editing from Savings updates the receive amount and returns to the normal QR.

- Spark not ready, ready channel, inbound liquidity greater than `0`, zero/variable amount:
  - A Lightning invoice is allowed.
  - A zero/variable Lightning invoice is allowed when inbound liquidity is greater than `0`, even though the sender could later choose an amount above the available inbound capacity.

- Spark not ready, ready channel, fixed amount less than or equal to inbound liquidity:
  - A normal BOLT11 invoice is created.
  - The unified QR includes Lightning.
  - The Spending tab shows the normal Lightning invoice.

- Spark not ready, ready channel, fixed amount greater than inbound liquidity:
  - A normal Lightning invoice is not shown.
  - The Auto and Spending tabs hide, and editing returns to the normal QR with Savings/onchain only.

## Invariants

- Auto tab availability and default tab selection are based on whether a Lightning invoice can be created for the current receive amount: always while Spark is ready.
- Without Spark, ready channels alone do not imply Auto availability; fixed receive amounts must also fit within ready inbound liquidity.
- The receive flow makes no Blocktank request to decide any of the above.
