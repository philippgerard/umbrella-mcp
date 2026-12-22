defmodule Mcp.Health.CompatibilityProjection do
  @moduledoc false

  alias Mcp.Repos.Health, as: Repo

  def for_connector("whoop"), do: Mcp.Health.Whoop.CompatibilityProjection
  def for_connector("withings"), do: Mcp.Health.Withings.CompatibilityProjection
  def for_connector(_connector), do: nil

  def project!(nil, _objects, _activated_objects, _receipt), do: :noop

  def project!(module, objects, activated_objects, receipt) do
    case module.project(objects, activated_objects, receipt) do
      {:ok, result} -> result
      {:error, reason} -> Repo.rollback(reason)
    end
  rescue
    _ -> Repo.rollback(:compatibility_projection_failed)
  end

  def after_commit(nil, _result), do: :ok
  def after_commit(_module, :noop), do: :ok

  def after_commit(module, result) do
    module.after_commit(result)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end
end
