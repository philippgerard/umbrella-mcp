defmodule Mcp.Llm.Overrides do
  @moduledoc """
  Runtime per-context (per-MCP) model overrides (§13.7 D4). The resolver consults
  these FIRST, but a model is ALWAYS re-validated against the config allow-list
  (`config :mcp, Mcp.Llm, models: [...]`) — a free-string / removed model is
  rejected at write and ignored at resolve (no model steering / SSRF). `task` nil
  applies to every task for the context.
  """
  import Ecto.Query
  alias Mcp.Repos.Llm, as: Repo
  alias Mcp.Llm.Override

  @doc """
  Selectable models for the picker + write-validation. The live OpenRouter catalog
  for the account (24h-cached, `Mcp.Llm.Models`), falling back to the config-curated
  list (`config :mcp, Mcp.Llm, models:`) when the catalog hasn't loaded.
  """
  def allow_list, do: Mcp.Llm.Models.list()

  def allowed?(model), do: model in allow_list()

  def list, do: Repo.all(from(o in Override, order_by: [asc: o.context, asc: o.task]))

  @doc "The validated override model for {context, task}, most-specific-wins, or nil."
  def model_for(context, task) do
    candidate =
      Repo.one(
        from o in Override,
          where: o.context == ^to_string(context) and o.task == ^to_string(task),
          select: o.model
      ) ||
        Repo.one(
          from o in Override,
            where: o.context == ^to_string(context) and is_nil(o.task),
            select: o.model
        )

    if candidate && allowed?(candidate), do: candidate, else: nil
  end

  @doc "Set a per-context (optionally per-task) override. Validated against the allow-list."
  def set(context, task, model, updated_by) do
    cond do
      not allowed?(model) ->
        {:error, :not_allowed}

      true ->
        clear(context, task)

        Repo.insert(%Override{
          context: to_string(context),
          task: task && to_string(task),
          model: model,
          updated_at: System.system_time(:second),
          updated_by: updated_by
        })
    end
  end

  def clear(context, task) do
    q = from(o in Override, where: o.context == ^to_string(context))

    q =
      if is_nil(task),
        do: where(q, [o], is_nil(o.task)),
        else: where(q, [o], o.task == ^to_string(task))

    Repo.delete_all(q)
    :ok
  end
end
