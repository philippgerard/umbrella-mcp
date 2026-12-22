defmodule Mcp.Tools.ObservationReply do
  @moduledoc false

  alias Anubis.Server.Response

  def reply({:ok, payload}, frame),
    do: {:reply, Response.json(Response.tool(), payload), frame}

  def reply({:error, message}, frame),
    do: {:reply, Response.error(Response.tool(), message), frame}
end
