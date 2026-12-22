defmodule Mcp.Ref do
  @moduledoc """
  Stable local object references.

  Refs are strict `life://...` URIs owned by code-registered target modules.
  They are public identifiers for cross-context links; target modules may
  resolve them to local state, but callers should persist the ref string rather
  than SQLite ids, provider ids, or filesystem paths.
  """

  defstruct [:uri, :target_type, :module, :id]

  @type t :: %__MODULE__{
          uri: String.t(),
          target_type: atom(),
          module: module(),
          id: String.t()
        }

  @default_targets [Mcp.Ref.VaultDocument, Mcp.Ref.TodoItem]

  @doc "Parse a strict canonical life:// ref."
  @spec parse(String.t()) :: {:ok, t()} | {:error, :invalid_ref | :unknown_target}
  def parse(uri) when is_binary(uri) do
    with %URI{
           scheme: "life",
           host: host,
           path: "/" <> path,
           query: nil,
           fragment: nil,
           userinfo: nil,
           port: nil
         } <- URI.parse(uri),
         [kind, id] <- String.split(path, "/", trim: true),
         true <-
           is_binary(host) and host != "" and host == String.downcase(host) and
             kind == String.downcase(kind),
         {:ok, module} <- target(host, kind),
         true <- module.valid_id?(id) do
      ref = %__MODULE__{
        uri: "life://#{host}/#{kind}/#{id}",
        target_type: module.target_type(),
        module: module,
        id: id
      }

      if ref.uri == uri, do: {:ok, ref}, else: {:error, :invalid_ref}
    else
      {:error, :unknown_target} -> {:error, :unknown_target}
      _ -> {:error, :invalid_ref}
    end
  end

  def parse(_), do: {:error, :invalid_ref}

  @doc "Resolve a ref to content-free target metadata."
  @spec resolve(String.t() | t()) :: {:ok, map()} | {:error, atom()}
  def resolve(ref) do
    with {:ok, parsed} <- coerce(ref), do: parsed.module.resolve(parsed)
  end

  @doc "True only when the target exists and is active."
  @spec exists?(String.t() | t()) :: boolean()
  def exists?(ref) do
    case resolve(ref) do
      {:ok, %{"status" => "active"}} -> true
      _ -> false
    end
  end

  @doc "Return content-free display/status metadata. Missing targets summarize as missing."
  @spec summary(String.t() | t()) :: {:ok, map()} | {:error, atom()}
  def summary(ref) do
    with {:ok, parsed} <- coerce(ref), do: parsed.module.summary(parsed)
  end

  @doc "The scope required to read/inspect the target reference."
  @spec required_scope(String.t() | t()) :: {:ok, String.t()} | {:error, atom()}
  def required_scope(ref) do
    with {:ok, parsed} <- coerce(ref), do: {:ok, parsed.module.required_scope()}
  end

  @doc "Capabilities supported by the reference target."
  @spec capabilities(String.t() | t()) :: {:ok, [atom()]} | {:error, atom()}
  def capabilities(ref) do
    with {:ok, parsed} <- coerce(ref), do: {:ok, parsed.module.capabilities()}
  end

  @doc "True when the reference target supports a capability such as `:evidence`."
  @spec supports?(String.t() | t(), atom()) :: boolean()
  def supports?(ref, capability) when is_atom(capability) do
    case capabilities(ref) do
      {:ok, capabilities} -> capability in capabilities
      _ -> false
    end
  end

  def supports?(_ref, _capability), do: false

  defp coerce(%__MODULE__{uri: uri}), do: parse(uri)
  defp coerce(uri), do: parse(uri)

  defp target(host, kind) do
    case Map.fetch(registry(), {host, kind}) do
      {:ok, module} -> {:ok, module}
      :error -> {:error, :unknown_target}
    end
  end

  defp registry do
    :mcp
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:targets, @default_targets)
    |> validate_targets!()
    |> Map.new(fn module -> {{module.host(), module.kind()}, module} end)
  end

  defp validate_targets!(targets) when is_list(targets) do
    targets
    |> Enum.map(&validate_target!/1)
    |> then(fn modules ->
      keys = Enum.map(modules, &{&1.host(), &1.kind()})
      target_types = Enum.map(modules, & &1.target_type())

      cond do
        Enum.uniq(keys) != keys ->
          raise ArgumentError, "duplicate ref targets configured"

        Enum.uniq(target_types) != target_types ->
          raise ArgumentError, "duplicate ref target types configured"

        true ->
          modules
      end
    end)
  end

  defp validate_targets!(_targets),
    do: raise(ArgumentError, "ref targets must be configured as a list of modules")

  defp validate_target!(module) when is_atom(module) do
    with {:module, ^module} <- Code.ensure_loaded(module),
         true <- function_exported?(module, :host, 0),
         true <- function_exported?(module, :kind, 0),
         true <- function_exported?(module, :target_type, 0),
         true <- function_exported?(module, :required_scope, 0),
         true <- function_exported?(module, :capabilities, 0),
         true <- function_exported?(module, :valid_id?, 1),
         true <- function_exported?(module, :resolve, 1),
         true <- function_exported?(module, :summary, 1),
         host when is_binary(host) <- module.host(),
         kind when is_binary(kind) <- module.kind(),
         true <- host != "" and host == String.downcase(host),
         true <- kind != "" and kind == String.downcase(kind),
         target_type when is_atom(target_type) <- module.target_type(),
         scope when is_binary(scope) <- module.required_scope(),
         capabilities when is_list(capabilities) <- module.capabilities(),
         true <- Enum.all?(capabilities, &is_atom/1) do
      module
    else
      _ -> raise ArgumentError, "invalid ref target configured: #{inspect(module)}"
    end
  end

  defp validate_target!(module),
    do: raise(ArgumentError, "invalid ref target configured: #{inspect(module)}")
end
