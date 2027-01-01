# Receive Liquidity Behavior

This document describes how the receive flow decides whether to show a Lightning invoice. Spark creates every invoice. When Spark is not ready, the Auto and Spending tabs hide and the flow shows Savings only. See [Spark.md](Spark.md#receiving) for Spark's side.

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

- Spark not ready:
  - No Lightning invoice is created.
  - The Auto and Spending tabs hide, and a selected Auto or Spending tab moves to Savings.
  - The QR is Savings/onchain only.
  - Editing from Savings updates the receive amount and returns to the normal QR.

## Invariants

- Auto tab availability and default tab selection are based on whether a Lightning invoice can be created for the current receive amount: always while Spark is ready.
- The receive flow makes no Blocktank request to decide any of the above.
