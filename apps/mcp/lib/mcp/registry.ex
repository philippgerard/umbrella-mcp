defmodule Mcp.Registry do
  @moduledoc """
  Static registry of MCP tool modules. Source of truth for which contexts expose
  which tools. anubis filters the per-connection surface from each tool's
  `__scopes__`; this module adds a fail-closed boot assertion (§10.0): every tool
  MUST declare at least one required scope, because anubis treats an empty scope
  list as allow-all — the opposite of our deny-by-default policy.
  """

  @tools [
    Mcp.Tools.Time,
    Mcp.Tools.TimeConvert,
    Mcp.Tools.Whoami,
    Mcp.Tools.GetContext,
    Mcp.Tools.DiagnosticsListSources,
    Mcp.Tools.DiagnosticsGetSourceSnapshot,
    Mcp.Tools.DiagnosticsListSyncFailures,
    Mcp.Tools.DiagnosticsGetSyncFailure,
    Mcp.Tools.PersonaGetToday,
    Mcp.Tools.PersonaListRituals,
    Mcp.Tools.PersonaListSignals,
    Mcp.Tools.PersonaPerformRitual,
    Mcp.Tools.PersonaRecordSignal,
    Mcp.Tools.LogbookWrite,
    Mcp.Tools.LogbookLink,
    Mcp.Tools.LogbookGet,
    Mcp.Tools.LogbookUpkeep,
    Mcp.Tools.LogbookUpkeepReport,
    Mcp.Tools.LogbookRead,
    Mcp.Tools.LogbookSearch,
    Mcp.Tools.KnowledgeSearch,
    Mcp.Tools.TimelineGetDay,
    Mcp.Tools.TimelineGetRange,
    Mcp.Tools.EnvironmentGetDay,
    Mcp.Tools.EnvironmentGetRange,
    Mcp.Tools.LocationSet,
    Mcp.Tools.TodoList,
    Mcp.Tools.TodoGet,
    Mcp.Tools.TodoCreate,
    Mcp.Tools.TodoUpdate,
    Mcp.Tools.TodoComplete,
    Mcp.Tools.TodoDelete,
    Mcp.Tools.TodoSync,
    Mcp.Tools.TodoCheckApprovalStatus,
    Mcp.Tools.TodoStatus,
    Mcp.Tools.TodoLinkEvidence,
    Mcp.Tools.TodoListEvidence,
    Mcp.Tools.TodoUnlinkEvidence,
    Mcp.Tools.InsightsDailyFactors,
    Mcp.Tools.InsightsCorrelate,
    Mcp.Tools.InsightsDiscoverPatterns,
    Mcp.Tools.InsightsListPatterns,
    Mcp.Tools.InsightsGetPattern,
    Mcp.Tools.InsightsGetPatternScan,
    Mcp.Tools.InsightsListPatternRuns,
    Mcp.Tools.InsightsGetPatternRun,
    Mcp.Tools.ZettelPostNote,
    Mcp.Tools.ZettelGetInbox,
    Mcp.Tools.ZettelKeepNote,
    Mcp.Tools.ZettelDiscardNote,
    Mcp.Tools.ZettelDiscardNotes,
    Mcp.Tools.ZettelSearchNotes,
    Mcp.Tools.ZettelDocGet,
    Mcp.Tools.ZettelDocSet,
    Mcp.Tools.ZettelDocHistory,
    Mcp.Tools.ZettelDocList,
    Mcp.Tools.HealthGetMetricCatalog,
    Mcp.Tools.HealthGetMetricSeries,
    Mcp.Tools.HealthGetResolvedDay,
    Mcp.Tools.HealthGetSessions,
    Mcp.Tools.HealthGetObservations,
    Mcp.Tools.HealthGetIntakeStatus,
    Mcp.Tools.HealthListQuantitySeries,
    Mcp.Tools.HealthGetQuantitySeriesPoints,
    Mcp.Tools.HealthGetSleepSessions,
    Mcp.Tools.HealthUpsertActivity,
    Mcp.Tools.HealthGetActivityEvents,
    Mcp.Tools.HealthDeleteActivity,
    Mcp.Tools.HealthUpsertBiometricDaily,
    Mcp.Tools.HealthGetBiometricDaily,
    Mcp.Tools.HealthDeleteBiometricDaily,
    Mcp.Tools.HealthUpsertBodyComposition,
    Mcp.Tools.HealthGetBodyComposition,
    Mcp.Tools.HealthDeleteBodyComposition,
    Mcp.Tools.HealthUpsertVitalMeasurement,
    Mcp.Tools.HealthGetVitalMeasurements,
    Mcp.Tools.HealthDeleteVitalMeasurement,
    Mcp.Tools.HealthUpsertBloodPanel,
    Mcp.Tools.HealthGetBloodPanels,
    Mcp.Tools.HealthGetBloodMarkers,
    Mcp.Tools.HealthListMarkers,
    Mcp.Tools.HealthDeleteBloodPanel,
    Mcp.Tools.HealthGetDailySummary,
    Mcp.Tools.HealthListSources,
    Mcp.Tools.HealthHealthCheck,
    Mcp.Tools.HealthWeightSeries,
    Mcp.Tools.HealthGetSymptomTaxonomy,
    Mcp.Tools.HealthReportSymptom,
    Mcp.Tools.HealthObserveSymptom,
    Mcp.Tools.HealthReviewSymptom,
    Mcp.Tools.HealthGetSymptoms,
    Mcp.Tools.HealthGetSymptomSummary,
    Mcp.Tools.HealthAddMedication,
    Mcp.Tools.HealthListMedications,
    Mcp.Tools.HealthUpdateMedication,
    Mcp.Tools.HealthDeleteMedication,
    Mcp.Tools.HealthAddSupplement,
    Mcp.Tools.HealthListSupplements,
    Mcp.Tools.HealthUpdateSupplement,
    Mcp.Tools.HealthDeleteSupplement,
    Mcp.Tools.HealthWhoopOauthStatus,
    Mcp.Tools.HealthWhoopForceSync,
    Mcp.Tools.HealthWhoopUnmappedSports,
    Mcp.Tools.HealthWithingsOauthStatus,
    Mcp.Tools.HealthWithingsForceSync,
    Mcp.Tools.MusicGetScrobbles,
    Mcp.Tools.MusicGetDailySummary,
    Mcp.Tools.MusicGetTopItems,
    Mcp.Tools.MusicGetSyncStatus,
    Mcp.Tools.MoodGetTaxonomy,
    Mcp.Tools.MoodReport,
    Mcp.Tools.MoodObserve,
    Mcp.Tools.MoodReview,
    Mcp.Tools.MoodList,
    Mcp.Tools.MoodGetDailySummary,
    Mcp.Tools.ParqetHelp,
    Mcp.Tools.ParqetStatus,
    Mcp.Tools.ParqetCreatePortfolio,
    Mcp.Tools.ParqetListPortfolios,
    Mcp.Tools.ParqetGetPortfolio,
    Mcp.Tools.ParqetArchivePortfolio,
    Mcp.Tools.ParqetAddCommodity,
    Mcp.Tools.ParqetAddRealEstate,
    Mcp.Tools.ParqetAddCustom,
    Mcp.Tools.ParqetAddCash,
    Mcp.Tools.ParqetAddLiability,
    Mcp.Tools.ParqetListHoldings,
    Mcp.Tools.ParqetUpdateHolding,
    Mcp.Tools.ParqetArchiveHolding,
    Mcp.Tools.ParqetHoldingEquity,
    Mcp.Tools.ParqetAddActivity,
    Mcp.Tools.ParqetAddActivities,
    Mcp.Tools.ParqetLogRentalIncome,
    Mcp.Tools.ParqetListActivities,
    Mcp.Tools.ParqetUpdateActivity,
    Mcp.Tools.ParqetDeleteActivity,
    Mcp.Tools.ParqetRevalueHolding,
    Mcp.Tools.ParqetListQuotes,
    Mcp.Tools.ParqetVoidQuote,
    Mcp.Tools.ParqetCreateRentSchedule,
    Mcp.Tools.ParqetListRentSchedules,
    Mcp.Tools.ParqetUpdateRentSchedule,
    Mcp.Tools.ParqetMaterializeRent,
    Mcp.Tools.ParqetGetSyncStatus,
    Mcp.Tools.ParqetListStaleViews,
    Mcp.Tools.ParqetMarkViewDeleted,
    Mcp.Tools.ParqetConnectUrl,
    Mcp.Tools.ParqetNetWorth,
    Mcp.Tools.ParqetGetRemotePortfolio,
    Mcp.Tools.ParqetSyncToParqet,
    Mcp.Tools.ParqetRebuildView,
    Mcp.Tools.CronListActions,
    Mcp.Tools.CronScheduleCreate,
    Mcp.Tools.CronScheduleList,
    Mcp.Tools.CronScheduleGet,
    Mcp.Tools.CronScheduleUpdate,
    Mcp.Tools.CronScheduleDelete,
    Mcp.Tools.CronScheduleRunNow,
    Mcp.Tools.CronCheckApprovalStatus,
    Mcp.Tools.KagiSearch,
    Mcp.Tools.KagiExtract,
    Mcp.Tools.CaldavListCalendars,
    Mcp.Tools.CaldavGetEvents,
    Mcp.Tools.CaldavGetUpcoming,
    Mcp.Tools.CaldavCreateEvent,
    Mcp.Tools.CaldavUpdateEvent,
    Mcp.Tools.CaldavDeleteEvent,
    Mcp.Tools.CaldavCheckApprovalStatus,
    Mcp.Tools.ContactsListAddressbooks,
    Mcp.Tools.ContactsList,
    Mcp.Tools.ContactsSearch,
    Mcp.Tools.ContactsGet,
    Mcp.Tools.ContactsBirthdays,
    Mcp.Tools.ContactsCreateContact,
    Mcp.Tools.ContactsUpdateContact,
    Mcp.Tools.ContactsDeleteContact,
    Mcp.Tools.ContactsCheckApprovalStatus,
    Mcp.Tools.AlpacaGetAccount,
    Mcp.Tools.AlpacaGetPositions,
    Mcp.Tools.AlpacaGetPosition,
    Mcp.Tools.AlpacaGetOrders,
    Mcp.Tools.AlpacaGetOrder,
    Mcp.Tools.AlpacaGetClock,
    Mcp.Tools.AlpacaGetCalendar,
    Mcp.Tools.AlpacaGetAsset,
    Mcp.Tools.AlpacaGetWatchlists,
    Mcp.Tools.AlpacaGetPortfolioHistory,
    Mcp.Tools.AlpacaGetStockBars,
    Mcp.Tools.AlpacaGetStockSnapshot,
    Mcp.Tools.AlpacaGetStockLatestQuote,
    Mcp.Tools.AlpacaGetStockLatestTrade,
    Mcp.Tools.AlpacaGetCryptoBars,
    Mcp.Tools.AlpacaPlaceStockOrder,
    Mcp.Tools.AlpacaCancelOrder,
    Mcp.Tools.AlpacaClosePosition,
    Mcp.Tools.AlpacaCheckApprovalStatus,
    Mcp.Tools.AlpacaListApprovalRequests,
    Mcp.Tools.ScalableStatus,
    Mcp.Tools.ScalableConnectUrl,
    Mcp.Tools.ScalableListCapabilities,
    Mcp.Tools.ScalableRead,
    Mcp.Tools.FinanceNetWorth,
    Mcp.Tools.FinanceBalances,
    Mcp.Tools.FinanceHoldings,
    Mcp.Tools.FoodGetDaySummary,
    Mcp.Tools.FoodGetEntries,
    Mcp.Tools.FoodGetEntry,
    Mcp.Tools.FoodGetGoals,
    Mcp.Tools.FoodGetWeightHistory,
    Mcp.Tools.FoodGetUserProfile,
    Mcp.Tools.FoodLogWeight,
    Mcp.Tools.FoodLogWater,
    Mcp.Tools.FoodSetGoals,
    Mcp.Tools.FoodSetUserProfile,
    Mcp.Tools.FoodLookupFood,
    Mcp.Tools.FoodLookupBarcode,
    Mcp.Tools.FoodLogFood,
    Mcp.Tools.FoodLogBarcode,
    Mcp.Tools.FoodGetNeedsReview,
    Mcp.Tools.FoodUpdateEntry,
    Mcp.Tools.FoodDeleteEntry,
    Mcp.Tools.FoodUpdateItem,
    Mcp.Tools.FoodDeleteItem,
    Mcp.Tools.FoodConfirmItem,
    Mcp.Tools.FoodReanalyzeEntry,
    Mcp.Tools.FoodQueryHistory,
    Mcp.Tools.FoodGetAdherenceSummary,
    Mcp.Tools.FoodComputeTargetGoals,
    Mcp.Tools.FoodRecalibrateGoals,
    Mcp.Tools.FoodAnalyzeCaffeine,
    Mcp.Tools.FoodExportCsv,
    Mcp.Tools.EmailSend,
    Mcp.Tools.EmailGetSendPolicy,
    Mcp.Tools.EmailCheckApprovalStatus,
    Mcp.Tools.EmailListMailboxes,
    Mcp.Tools.EmailListMessages,
    Mcp.Tools.EmailSearch,
    Mcp.Tools.EmailGetMessage,
    Mcp.Tools.EmailSaveDraft,
    Mcp.Tools.BankHealth,
    Mcp.Tools.BankListSessions,
    Mcp.Tools.BankListAccounts,
    Mcp.Tools.BankSetAccountLabel,
    Mcp.Tools.BankListTransactions,
    Mcp.Tools.BankLatestBalances,
    Mcp.Tools.BankListCategories,
    Mcp.Tools.BankCreateCategory,
    Mcp.Tools.BankDeleteCategory,
    Mcp.Tools.BankListNudges,
    Mcp.Tools.BankAckNudge,
    Mcp.Tools.BankReportSummary,
    Mcp.Tools.BankReportByMonth,
    Mcp.Tools.BankReportByCounterparty,
    Mcp.Tools.BankReportByCategory,
    Mcp.Tools.BankReportRecurring,
    Mcp.Tools.BankSuggestRules,
    Mcp.Tools.BankListCategoryRules,
    Mcp.Tools.BankAddCategoryRule,
    Mcp.Tools.BankDeleteCategoryRule,
    Mcp.Tools.BankSetTransactionCategory,
    Mcp.Tools.BankRecategorize,
    Mcp.Tools.BankListMerchantAliases,
    Mcp.Tools.BankAddMerchantAlias,
    Mcp.Tools.BankDeleteMerchantAlias,
    Mcp.Tools.BankNormalizeMerchants,
    Mcp.Tools.BankSuggestMerchantAliases,
    Mcp.Tools.CrmLogInteraction,
    Mcp.Tools.CrmListInteractions,
    Mcp.Tools.CrmDeleteInteraction,
    Mcp.Tools.CrmAddNote,
    Mcp.Tools.CrmUpdateNote,
    Mcp.Tools.CrmDeleteNote,
    Mcp.Tools.CrmGetProfile,
    Mcp.Tools.CrmListContacts,
    Mcp.Tools.CrmSearch,
    Mcp.Tools.CrmSetCadence,
    Mcp.Tools.CrmGetOverdue,
    Mcp.Tools.CrmTagContact,
    Mcp.Tools.CrmUntagContact,
    Mcp.Tools.CrmListOrphans,
    Mcp.Tools.CrmRelinkContact,
    Mcp.Tools.CrmForgetContact,
    Mcp.Tools.CrmListChatActivity,
    Mcp.Tools.VaultIngest,
    Mcp.Tools.VaultListDocuments,
    Mcp.Tools.VaultGetDocument,
    Mcp.Tools.VaultSearch,
    Mcp.Tools.VaultUpdateDocument,
    Mcp.Tools.VaultReprocess,
    Mcp.Tools.VaultDeleteDocument,
    Mcp.Tools.TriggerList,
    Mcp.Tools.TriggerGet,
    Mcp.Tools.TriggerCreate,
    Mcp.Tools.TriggerUpdate,
    Mcp.Tools.TriggerDelete,
    Mcp.Tools.TriggerFireNow,
    Mcp.Tools.TriggerCheckApprovalStatus,
    Mcp.Tools.TriggerHistory,
    Mcp.Tools.TriggerListTopics,
    Mcp.Tools.TriggerListMetrics
  ]

  @spec tools() :: [module()]
  def tools, do: @tools

  @spec tool_names() :: [String.t()]
  def tool_names, do: Enum.map(@tools, & &1.name())

  @spec count() :: non_neg_integer()
  def count, do: length(@tools)

  # ── approval / auto-execution profiles (derived, not hardcoded) ─────────────

  @max_descriptor 120

  @doc "A tool's `Mcp.Approvals.ToolPolicy` (its declared `policy/0`), or the inert default."
  @spec policy_for(String.t()) :: Mcp.Approvals.ToolPolicy.t()
  def policy_for(tool_name) do
    case Enum.find(@tools, &(&1.name() == tool_name)) do
      nil -> %Mcp.Approvals.ToolPolicy{}
      mod -> module_policy(mod)
    end
  end

  @doc """
  A tool's optional `listing_descriptor/1` for `effect`, or nil when it declares
  none. Truncated so one oversized effect field cannot bloat a listing of 100.
  See `Mcp.Tool.listing_descriptor/1`.
  """
  @spec listing_descriptor(String.t(), map()) :: String.t() | nil
  def listing_descriptor(tool_name, effect) do
    with mod when not is_nil(mod) <- Enum.find(@tools, &(&1.name() == tool_name)),
         # Force-load: function_exported?/3 is false for not-yet-loaded modules.
         _ <- Code.ensure_loaded(mod),
         true <- function_exported?(mod, :listing_descriptor, 1),
         d when is_binary(d) <- mod.listing_descriptor(effect) do
      String.slice(d, 0, @max_descriptor)
    else
      _ -> nil
    end
  end

  @doc "Names of tools that route through the §13.5 approval gate (policy.sensitive)."
  @spec sensitive_tools() :: [String.t()]
  def sensitive_tools, do: filter_names(& &1.sensitive)

  @doc "Names of tools that may carry a delegated auto-execution policy (policy.auto_grantable)."
  @spec auto_grantable_tools() :: [String.t()]
  def auto_grantable_tools, do: filter_names(& &1.auto_grantable)

  defp filter_names(pred) do
    @tools
    |> Enum.filter(fn mod -> pred.(module_policy(mod)) end)
    |> Enum.map(& &1.name())
    |> Enum.sort()
  end

  defp module_policy(mod) do
    # Force-load: function_exported?/3 is false for not-yet-loaded modules.
    Code.ensure_loaded(mod)
    if function_exported?(mod, :policy, 0), do: mod.policy(), else: %Mcp.Approvals.ToolPolicy{}
  end

  @doc """
  Raises unless every registered tool declares a non-empty `__scopes__` (the
  anubis gate). Prevents a tool from silently becoming visible/callable to every
  connection. Called at boot so a fail-open misconfiguration refuses to start.
  """
  @spec assert_scopes!() :: :ok
  def assert_scopes! do
    offenders =
      Enum.filter(@tools, fn mod ->
        # Force-load: function_exported?/3 is false for not-yet-loaded modules
        # (lazy loading in dev/test would give false negatives here).
        Code.ensure_loaded(mod)
        scopes = if function_exported?(mod, :__scopes__, 0), do: mod.__scopes__(), else: []
        scopes in [nil, []]
      end)

    if offenders != [] do
      raise """
      Fail-closed scope check failed: these MCP tools declare no required scopes \
      (anubis would expose them to ALL connections): #{inspect(offenders)}. \
      Add `scopes: [..]` to `use Anubis.Server.Component`.
      """
    end

    :ok
  end
end
