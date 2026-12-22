defmodule Mcp.Inspector.Collection do
  @moduledoc "A fail-closed declaration of one Inspector collection."

  alias Mcp.Inspector.{Field, Relation}

  @enforce_keys [
    :context,
    :name,
    :title,
    :table,
    :repo,
    :classification,
    :primary_key,
    :fields,
    :preview_fields,
    :detail_fields,
    :lazy_fields,
    :searchable_fields,
    :filterable_fields,
    :sortable_fields,
    :default_sort,
    :default_direction,
    :semantic_warning
  ]
  defstruct [
    :context,
    :name,
    :title,
    :table,
    :repo,
    :classification,
    :primary_key,
    :fields,
    :preview_fields,
    :detail_fields,
    :lazy_fields,
    :searchable_fields,
    :filterable_fields,
    :sortable_fields,
    :default_sort,
    :default_direction,
    :semantic_warning,
    relations: []
  ]

  @type t :: %__MODULE__{
          context: atom(),
          name: atom(),
          title: String.t(),
          table: String.t(),
          repo: module(),
          classification: atom(),
          primary_key: [atom()],
          fields: [Field.t()],
          preview_fields: [atom()],
          detail_fields: [atom()],
          lazy_fields: [atom()],
          searchable_fields: [atom()],
          filterable_fields: [atom()],
          sortable_fields: [atom()],
          default_sort: atom(),
          default_direction: :asc | :desc,
          semantic_warning: String.t(),
          relations: [Relation.t()]
        }
end
