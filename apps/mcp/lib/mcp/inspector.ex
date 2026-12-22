defmodule Mcp.Inspector do
  @moduledoc """
  Curated, owner-only read access to explicitly cataloged MCP store records.

  This boundary accepts context, collection, filter, and sort identifiers only
  after resolving them through `Mcp.Inspector.Catalog`. It never accepts SQL,
  table names, database paths, or filesystem paths from callers.
  """

  alias Mcp.Inspector.{Catalog, Collection, Page, Query, Row}

  @doc "The contexts that the Inspector explicitly exposes."
  defdelegate contexts(), to: Catalog

  @doc "Catalog declarations for a context; unknown contexts return an empty list."
  defdelegate collections(context), to: Catalog

  @doc "Fetch one catalog declaration."
  defdelegate collection(context, name), to: Catalog, as: :fetch

  @doc """
  List one fixed 50-row keyset page.

  Supported options (atom or string keys) are `q`, `filters`, `sort`,
  `direction`, and the opaque `cursor` returned by the previous page.
  """
  @spec list_rows(atom() | String.t(), atom() | String.t(), map() | keyword()) ::
          {:ok, Page.t()} | {:error, term()}
  def list_rows(context, collection, opts \\ %{}) do
    with {:ok, %Collection{} = declaration} <- Catalog.fetch(context, collection),
         {:ok, database} <- database(declaration) do
      instrument(declaration, :list, fn -> Query.list(declaration, opts, database) end)
    end
  end

  @doc """
  Fetch every allowed field for one row, including catalog-declared lazy data.

  `id` is normally `Mcp.Inspector.Row.id` from a list result. A scalar is also
  accepted for a single-column primary key and a map for a composite key.
  """
  @spec get_row(atom() | String.t(), atom() | String.t(), term()) ::
          {:ok, Row.t()} | {:error, term()}
  def get_row(context, collection, id) do
    with {:ok, %Collection{} = declaration} <- Catalog.fetch(context, collection),
         {:ok, database} <- database(declaration) do
      instrument(declaration, :get, fn -> Query.get(declaration, id, database) end)
    end
  end

  defp database(collection) do
    case Application.get_env(:mcp, collection.repo, []) |> Keyword.get(:database) do
      database when is_binary(database) and database != "" -> {:ok, database}
      _ -> {:error, :database_unavailable}
    end
  end

  defp instrument(collection, operation, fun) do
    started = System.monotonic_time()
    result = normalize_result(fun.())

    row_count =
      case result do
        {:ok, %Page{rows: rows}} -> length(rows)
        {:ok, %Row{}} -> 1
        _ -> 0
      end

    :telemetry.execute(
      [:mcp, :inspector, :query],
      %{duration: System.monotonic_time() - started, row_count: row_count},
      %{
        context: collection.context,
        collection: collection.name,
        operation: operation,
        outcome: outcome(result)
      }
    )

    result
  end

  defp outcome({:ok, _}), do: :ok
  defp outcome({:error, :timeout}), do: :timeout
  defp outcome({:error, {:schema_drift, _}}), do: :schema_drift
  defp outcome({:error, _}), do: :error

  defp normalize_result({:error, :query_timeout}), do: {:error, :timeout}
  defp normalize_result(result), do: result
end
