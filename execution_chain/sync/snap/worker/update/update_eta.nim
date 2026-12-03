# Nimbus
# Copyright (c) 2023-2026 Status Research & Development GmbH
# Licensed and distributed under either of
#   * MIT license (license terms in the root directory or at
#     https://opensource.org/licenses/MIT).
#   * Apache v2 license (license terms in the root directory or at
#     https://www.apache.org/licenses/LICENSE-2.0).
# at your option. This file may not be copied, modified, or distributed
# except according to those terms.

{.push raises:[].}

import
  pkg/[chronos, metrics],
  ../../../../utils/simple_eta,
  ../worker_desc

declareGauge nec_snap_accounts_eta_secs, "" &
  "Estimated seconds until current accounts download terminates"

declareGauge nec_snap_dbimport_eta_secs, "" &
  "Estimated seconds until current Core DB import terminates"

# ------------------------------------------------------------------------------
# Public functions
# ------------------------------------------------------------------------------

proc accEtaInit*(ctx: SnapCtxRef) =
  ctx.pool.etaAccounts.init fetchAccountEtaDisplayThreshold
  metrics.set(nec_snap_accounts_eta_secs, 0)

proc accEtaUpdate*(ctx: SnapCtxRef, y: float) =
  ctx.pool.etaAccounts.apply y
  # Syncing headers against Genesis often takes quite long. At the same time,
  # state downloading is triggered quite early and stalling long before the
  # headers have all been downloaded. Updating account download metrics are
  # are suppressed in this case to avoid ugly/useless display.
  if ctx.pool.headerSync == HeaderGenSyncing:
    return
  ctx.pool.etaAccounts.eta().isErrOr:
    metrics.set(nec_snap_accounts_eta_secs, value.seconds)

proc dbImportEtaInit*(ctx: SnapCtxRef) =
  ctx.pool.etaDbImport.init()
  metrics.set(nec_snap_dbimport_eta_secs, 0)

proc dbImportEtaUpdate*(ctx: SnapCtxRef, y: float) =
  ctx.pool.etaDbImport.apply y
  ctx.pool.etaDbImport.eta().isErrOr:
    metrics.set(nec_snap_dbimport_eta_secs, value.seconds)

# ------------------------------------------------------------------------------
# End
# ------------------------------------------------------------------------------
