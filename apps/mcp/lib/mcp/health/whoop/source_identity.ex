defmodule Mcp.Health.Whoop.SourceIdentity do
  @moduledoc false

  def from_profile(%{"user_id" => user_id}) when is_integer(user_id) and user_id > 0 do
    from_user_id(user_id)
  end

  def from_profile(%{"user_id" => user_id}) when is_binary(user_id) do
    case Integer.parse(user_id) do
      {parsed, ""} when parsed > 0 -> from_user_id(parsed)
      _ -> {:error, "invalid_source_identity"}
    end
  end

  def from_profile(_profile), do: {:error, "invalid_source_identity"}

  defp from_user_id(user_id) do
    digest =
      :sha256
      |> :crypto.hash(to_string(user_id))
      |> Base.encode16(case: :lower)

    {:ok, "account:#{digest}"}
  end
end
