# Playground — NR7101 / RG502Q-EA

This fork is an experimental playground. The goal has two steps, in this
order: get things working for both of us on our own units, then prepare
what worked for upstream. Nothing on the playground branch is a product;
it is a place to try, measure and keep the evidence.

Upstream is ddimension/wwand — an active project, and where the fixes
should end up. This is not a fork in the "we maintain our own wwand" sense:
every functional patch that ever lived on the fork's older branches is
already upstream, or was replaced there by something better.

## What runs where

- The units run one pin: the ddimension feed's `1.10.0_pre35` = `748ee4a3`
  (`mipsel_24kc`, OpenWrt 25.12). One unit is on stock 25.12.4 with the
  feed apks; the bench units run the same commit built from source on
  25.12.6.
- Upstream `main` is ahead (`1.10.0_pre52` = `0a3aa35d` when this was
  written). It is an evaluation lane, not what the units run.

## Branches

| branch | what it is |
|---|---|
| `main` | a mirror of upstream `main`. Never commit here; it only moves when upstream does. |
| `playground/nr7101-rg502q` | the shared experimental line, based on the pin the units run. This is where we work. |
| `pr/<topic>` | one experiment that worked on both units, rebased onto current upstream `main`, with tests. The shape an upstream PR is made from. |
| `feat/`, `bench/`, `upstream/`, `rebase-*`, `rsim-*` | history. Nothing in them is missing from upstream. Kept for the evidence pointers; safe to ignore. |

## Rules

1. **One experiment, one commit, on the record.** The commit message says
   what was wrong, what was tried, and what was measured.
2. **A fix is a fix on both units.** "Works on mine" is a data point. A
   result names the commit and the package version it was measured on.
3. **The card is the expensive part.** No experiment writes a SIM/eUICC or
   spends an activation code without the owner of that card agreeing in the
   issue first. Read-only probes are free to run.
4. **No identity in the repo.** No activation codes, EIDs, ICCIDs, IMEIs or
   full MACs in commits, issues or logs.
5. **Fork-only workarounds expire.** Each one either becomes a `pr/<topic>`
   or is deleted; nothing stays "temporary" on the playground branch.

## Where we talk

Issues in this repository — one issue per problem; this README for the
rules. Upstream submissions are prepared here and sent by the repository
owner.
