<!--
SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
SPDX-License-Identifier: MIT
-->

# Graph change events with ash_hooks

[ash_hooks](https://hex.pm/packages/ash_hooks) handles webhooks for Ash in both
directions: it verifies and deduplicates inbound provider webhooks, and it signs
and delivers outbound ones. An ash_age resource is an ordinary Ash resource, so
ash_hooks works with it as it does with any other, and ash_age needs no option
for it. Set up ash_hooks from [its documentation](https://hexdocs.pm/ash_hooks);
[Verify any sender](https://hexdocs.pm/ash_hooks/verify-any-sender.html) covers
inbound providers.

## Edges are part of the action

`AshAge.Changes.CreateEdge` and `AshAge.Changes.DestroyEdge` are `after_action`
changes. They run inside the action's transaction, after the vertex write. Anything
that observes the action's result sees the edge write as part of it, and a rollback
undoes the vertex and the edge together.

## Replay repeated requests

An inbound handler can create or update ash_age resources. Use a request key to
admit the write and store its response in the same transaction. Matching retries
replay the stored response. See
[request admission and response replay](idempotent-upserts.md).
