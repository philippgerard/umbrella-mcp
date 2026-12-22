defmodule Mcp.Inspector.Query do
  @moduledoc false

  alias Mcp.Inspector.{Catalog, Collection, Connection, Field, Page, Row}

  @page_size 50
  @max_filters 12
  @max_filter_bytes 1_024
  @max_query_bytes 256

  @doc false
  def list(%Collection{} = collection, opts, database) do
    with {:ok, query} <- normalize_list_options(collection, opts) do
      Connection.run(database, fn connection ->
        with :ok <- validate_schema(connection, collection) do
          select_page(connection, collection, query)
        end
      end)
    end
  end

  @doc false
  def get(%Collection{} = collection, id, database) do
    with {:ok, identity} <- decode_identity(collection, id) do
      Connection.run(database, fn connection ->
        with :ok <- validate_schema(connection, collection) do
          select_one(connection, collection, identity)
        end
      end)
    end
  end

  @doc false
  def validate_database(%Collection{} = collection, database) do
    Connection.run(database, &validate_schema(&1, collection))
  end

  @doc false
  def validate_schema(connection, %Collection{} = collection) do
    with :ok <- validate_identifiers(collection),
         {:ok, %{rows: [["table"]]}} <-
           Connection.query(
             connection,
             "SELECT type FROM sqlite_schema WHERE name = ? LIMIT 1",
             [collection.table]
           ),
         {:ok, %{rows: rows}} <-
           Connection.query(
             connection,
             "PRAGMA table_info(#{quote_identifier(collection.table)})"
           ) do
      drift = schema_drift(collection, rows)

      if drift == %{} do
        :ok
      else
        emit_schema_drift(collection, drift)
        {:error, {:schema_drift, drift}}
      end
    else
      _ ->
        drift = %{missing_table: true}
        emit_schema_drift(collection, drift)
        {:error, {:schema_drift, drift}}
    end
  end

  defp select_page(connection, collection, query) do
    fields = list_fields(collection, query.sort)
    order_fields = order_fields(collection, query.sort)

    with {:ok, cursor_sql, cursor_args} <- cursor_clause(collection, query, order_fields) do
      conditions = query.conditions ++ cursor_sql
      where = if conditions == [], do: "", else: " WHERE " <> Enum.join(conditions, " AND ")

      sql =
        "SELECT " <>
          Enum.map_join(fields, ", ", &quote_field/1) <>
          " FROM " <>
          quote_identifier(collection.table) <>
          where <>
          " ORDER BY " <>
          Enum.map_join(order_fields, ", ", fn field ->
            quote_field(field) <> " " <> direction_sql(query.direction)
          end) <>
          " LIMIT #{@page_size + 1}"

      args = query.args ++ cursor_args

      with {:ok, %{rows: rows}} <- Connection.query(connection, sql, args) do
        {shown, overflow} = Enum.split(rows, @page_size)
        row_structs = Enum.map(shown, &row(collection, fields, &1, :list))

        next_cursor =
          if overflow == [] or shown == [] do
            nil
          else
            values = shown |> List.last() |> row_values(fields) |> cursor_values(order_fields)
            encode_cursor(collection, query, values)
          end

        {:ok,
         %Page{
           collection: collection,
           rows: row_structs,
           next_cursor: next_cursor,
           sort: query.sort.name,
           direction: query.direction
         }}
      end
    end
  end

  defp select_one(connection, collection, identity) do
    fields = collection.fields

    predicates =
      Enum.map(collection.primary_key, fn name ->
        quote_identifier(Atom.to_string(name)) <> " IS ?"
      end)

    sql =
      "SELECT " <>
        Enum.map_join(fields, ", ", &quote_field/1) <>
        " FROM " <>
        quote_identifier(collection.table) <>
        " WHERE " <>
        Enum.join(predicates, " AND ") <>
        " LIMIT 1"

    case Connection.query(connection, sql, identity) do
      {:ok, %{rows: [values]}} -> {:ok, row(collection, fields, values, :detail)}
      {:ok, %{rows: []}} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp normalize_list_options(collection, opts) when is_map(opts) or is_list(opts) do
    with {:ok, sort} <- normalize_sort(collection, option(opts, :sort)),
         {:ok, direction} <- normalize_direction(option(opts, :direction), collection),
         {:ok, conditions, args, normalized_filters} <- normalize_filters(collection, opts),
         {:ok, q_conditions, q_args, q} <- normalize_query(collection, option(opts, :q)),
         fingerprint <- fingerprint(normalized_filters, q),
         {:ok, cursor} <-
           decode_cursor(
             collection,
             option(opts, :cursor),
             sort,
             direction,
             fingerprint
           ) do
      {:ok,
       %{
         sort: sort,
         direction: direction,
         conditions: conditions ++ q_conditions,
         args: args ++ q_args,
         filters: normalized_filters,
         q: q,
         fingerprint: fingerprint,
         cursor: cursor
       }}
    end
  end

  defp normalize_list_options(_, _), do: {:error, :invalid_options}

  defp normalize_sort(collection, nil), do: Catalog.field(collection, collection.default_sort)

  defp normalize_sort(collection, name) do
    with {:ok, %Field{sortable?: true} = field} <- Catalog.field(collection, name) do
      {:ok, field}
    else
      _ -> {:error, :invalid_sort}
    end
  end

  defp normalize_direction(nil, collection), do: {:ok, collection.default_direction}
  defp normalize_direction(:asc, _collection), do: {:ok, :asc}
  defp normalize_direction("asc", _collection), do: {:ok, :asc}
  defp normalize_direction(:desc, _collection), do: {:ok, :desc}
  defp normalize_direction("desc", _collection), do: {:ok, :desc}
  defp normalize_direction(_, _collection), do: {:error, :invalid_direction}

  defp normalize_filters(collection, opts) do
    filters = option(opts, :filters) || %{}

    entries =
      cond do
        is_map(filters) -> Enum.map(filters, fn {field, spec} -> {field, spec} end)
        is_list(filters) -> Enum.map(filters, &list_filter/1)
        true -> :invalid
      end

    cond do
      entries == :invalid ->
        {:error, :invalid_filters}

      length(entries) > @max_filters ->
        {:error, :too_many_filters}

      true ->
        Enum.reduce_while(entries, {:ok, [], [], []}, fn entry, {:ok, sql, args, specs} ->
          case normalize_filter(collection, entry) do
            {:ok, condition, values, spec} ->
              {:cont, {:ok, sql ++ [condition], args ++ values, specs ++ [spec]}}

            {:error, reason} ->
              {:halt, {:error, reason}}
          end
        end)
    end
  end

  defp list_filter(filter) when is_map(filter) do
    {map_value(filter, :field), %{op: map_value(filter, :op), value: map_value(filter, :value)}}
  end

  defp list_filter(_), do: {:invalid, :invalid}

  defp normalize_filter(collection, {field_name, raw_spec}) do
    with {:ok, %Field{} = field} <- Catalog.field(collection, field_name),
         false <- field.filter_ops == [],
         {:ok, op, raw_value} <- filter_spec(field, raw_spec),
         true <- op in field.filter_ops,
         {:ok, value} <- cast_filter(field, op, raw_value) do
      {condition, values} = filter_sql(field, op, value)
      {:ok, condition, values, {field.name, op, value}}
    else
      _ -> {:error, :invalid_filter}
    end
  end

  defp filter_spec(_field, spec) when is_map(spec) do
    op = map_value(spec, :op)
    value = map_value(spec, :value)

    case filter_op(op) do
      {:ok, op} -> {:ok, op, value}
      :error -> {:error, :invalid_filter}
    end
  end

  defp filter_spec(field, value) do
    default = if :exact in field.filter_ops, do: :exact, else: List.first(field.filter_ops)
    {:ok, default, value}
  end

  defp filter_op(:contains), do: {:ok, :contains}
  defp filter_op("contains"), do: {:ok, :contains}
  defp filter_op(:exact), do: {:ok, :exact}
  defp filter_op("exact"), do: {:ok, :exact}
  defp filter_op(:gte), do: {:ok, :gte}
  defp filter_op("gte"), do: {:ok, :gte}
  defp filter_op(:lte), do: {:ok, :lte}
  defp filter_op("lte"), do: {:ok, :lte}
  defp filter_op(_), do: :error

  defp cast_filter(_field, :exact, nil), do: {:ok, nil}

  defp cast_filter(%Field{type: type}, _op, value) when type in [:integer, :boolean] do
    parse_integer(value)
  end

  defp cast_filter(%Field{type: :timestamp, interpretation: :unix_ms}, _op, value) do
    parse_integer(value)
  end

  defp cast_filter(%Field{type: :float}, _op, value), do: parse_number(value)

  defp cast_filter(_field, _op, value) when is_binary(value) do
    if byte_size(value) <= @max_filter_bytes, do: {:ok, value}, else: {:error, :invalid_filter}
  end

  defp cast_filter(_field, _op, value) when is_integer(value) or is_float(value),
    do: {:ok, to_string(value)}

  defp cast_filter(_, _, _), do: {:error, :invalid_filter}

  defp parse_integer(value) when is_integer(value), do: {:ok, value}
  defp parse_integer(true), do: {:ok, 1}
  defp parse_integer(false), do: {:ok, 0}
  defp parse_integer("true"), do: {:ok, 1}
  defp parse_integer("false"), do: {:ok, 0}

  defp parse_integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {integer, ""} -> {:ok, integer}
      _ -> {:error, :invalid_filter}
    end
  end

  defp parse_integer(_), do: {:error, :invalid_filter}

  defp parse_number(value) when is_integer(value) or is_float(value), do: {:ok, value}

  defp parse_number(value) when is_binary(value) do
    case Float.parse(value) do
      {number, ""} -> {:ok, number}
      _ -> {:error, :invalid_filter}
    end
  end

  defp parse_number(_), do: {:error, :invalid_filter}

  defp filter_sql(field, :exact, nil), do: {quote_field(field) <> " IS NULL", []}
  defp filter_sql(field, :exact, value), do: {quote_field(field) <> " IS ?", [value]}

  defp filter_sql(field, :contains, value) do
    {"instr(lower(CAST(#{quote_field(field)} AS TEXT)), lower(?)) > 0", [value]}
  end

  defp filter_sql(field, :gte, value), do: {quote_field(field) <> " >= ?", [value]}
  defp filter_sql(field, :lte, value), do: {quote_field(field) <> " <= ?", [value]}

  defp normalize_query(_collection, nil), do: {:ok, [], [], nil}
  defp normalize_query(_collection, ""), do: {:ok, [], [], nil}

  defp normalize_query(collection, q) when is_binary(q) and byte_size(q) <= @max_query_bytes do
    fields =
      collection.searchable_fields
      |> Enum.map(fn name ->
        {:ok, field} = Catalog.field(collection, name)
        field
      end)

    if fields == [] do
      {:error, :search_not_supported}
    else
      condition =
        fields
        |> Enum.map(fn field ->
          "instr(lower(CAST(#{quote_field(field)} AS TEXT)), lower(?)) > 0"
        end)
        |> Enum.join(" OR ")

      {:ok, ["(" <> condition <> ")"], List.duplicate(q, length(fields)), q}
    end
  end

  defp normalize_query(_, _), do: {:error, :invalid_query}

  defp cursor_clause(_collection, %{cursor: nil}, _fields), do: {:ok, [], []}

  defp cursor_clause(_collection, query, fields) do
    {terms, args} = after_terms(fields, query.cursor, query.direction)
    {:ok, ["(" <> Enum.join(terms, " OR ") <> ")"], args}
  end

  defp after_terms(fields, values, direction) do
    fields
    |> Enum.with_index()
    |> Enum.reduce({[], []}, fn {field, index}, {terms, all_args} ->
      prefix = Enum.take(Enum.zip(fields, values), index)
      value = Enum.at(values, index)

      prefix_sql = Enum.map(prefix, fn {item, _} -> quote_field(item) <> " IS ?" end)
      prefix_args = Enum.map(prefix, &elem(&1, 1))
      {comparison, comparison_args} = after_comparison(field, value, direction)
      term = Enum.join(prefix_sql ++ [comparison], " AND ")
      {terms ++ ["(" <> term <> ")"], all_args ++ prefix_args ++ comparison_args}
    end)
  end

  defp after_comparison(field, nil, :asc), do: {quote_field(field) <> " IS NOT NULL", []}
  defp after_comparison(_field, nil, :desc), do: {"0", []}
  defp after_comparison(field, value, :asc), do: {quote_field(field) <> " > ?", [value]}

  defp after_comparison(field, value, :desc) do
    {"(" <> quote_field(field) <> " < ? OR " <> quote_field(field) <> " IS NULL)", [value]}
  end

  defp decode_cursor(_collection, nil, _sort, _direction, _fingerprint), do: {:ok, nil}
  defp decode_cursor(_collection, "", _sort, _direction, _fingerprint), do: {:ok, nil}

  defp decode_cursor(collection, token, sort, direction, fingerprint)
       when is_binary(token) and byte_size(token) <= 4_096 do
    expected_fields = order_fields(collection, sort)

    with {:ok, json} <- Base.url_decode64(token, padding: false),
         {:ok,
          %{
            "v" => 1,
            "context" => context,
            "collection" => name,
            "sort" => cursor_sort,
            "direction" => cursor_direction,
            "fingerprint" => cursor_fingerprint,
            "values" => values
          }} <- Jason.decode(json),
         true <- context == Atom.to_string(collection.context),
         true <- name == Atom.to_string(collection.name),
         true <- cursor_sort == Atom.to_string(sort.name),
         true <- cursor_direction == Atom.to_string(direction),
         true <- cursor_fingerprint == fingerprint,
         true <- is_list(values) and length(values) == length(expected_fields),
         {:ok, values} <- cast_cursor(expected_fields, values) do
      {:ok, values}
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  defp decode_cursor(_, _, _, _, _), do: {:error, :invalid_cursor}

  defp cast_cursor(fields, values) do
    fields
    |> Enum.zip(values)
    |> Enum.reduce_while({:ok, []}, fn {field, value}, {:ok, cast} ->
      case cast_filter(field, :exact, value) do
        {:ok, value} -> {:cont, {:ok, cast ++ [value]}}
        _ -> {:halt, {:error, :invalid_cursor}}
      end
    end)
  end

  defp encode_cursor(collection, query, values) do
    Jason.encode!(%{
      "v" => 1,
      "context" => Atom.to_string(collection.context),
      "collection" => Atom.to_string(collection.name),
      "sort" => Atom.to_string(query.sort.name),
      "direction" => Atom.to_string(query.direction),
      "fingerprint" => query.fingerprint,
      "values" => values
    })
    |> Base.url_encode64(padding: false)
  end

  defp decode_identity(collection, token) when is_binary(token) do
    case decode_identity_token(collection, token) do
      {:ok, values} -> cast_identity(collection, values)
      :error when length(collection.primary_key) == 1 -> cast_identity(collection, [token])
      :error -> {:error, :invalid_id}
    end
  end

  defp decode_identity(collection, values) when is_map(values) do
    identity = Enum.map(collection.primary_key, &map_value(values, &1))

    if Enum.any?(identity, &is_nil/1),
      do: {:error, :invalid_id},
      else: cast_identity(collection, identity)
  end

  defp decode_identity(collection, value) when length(collection.primary_key) == 1,
    do: cast_identity(collection, [value])

  defp decode_identity(_, _), do: {:error, :invalid_id}

  defp decode_identity_token(collection, token) when byte_size(token) <= 4_096 do
    with {:ok, json} <- Base.url_decode64(token, padding: false),
         {:ok,
          %{
            "v" => 1,
            "context" => context,
            "collection" => name,
            "values" => values
          }} <- Jason.decode(json),
         true <- context == Atom.to_string(collection.context),
         true <- name == Atom.to_string(collection.name),
         true <- is_list(values) and length(values) == length(collection.primary_key) do
      {:ok, values}
    else
      _ -> :error
    end
  end

  defp decode_identity_token(_, _), do: :error

  defp cast_identity(collection, values) do
    collection.primary_key
    |> Enum.zip(values)
    |> Enum.reduce_while({:ok, []}, fn {name, value}, {:ok, cast} ->
      {:ok, field} = Catalog.field(collection, name)

      case cast_filter(field, :exact, value) do
        {:ok, value} when not is_nil(value) -> {:cont, {:ok, cast ++ [value]}}
        _ -> {:halt, {:error, :invalid_id}}
      end
    end)
  end

  defp row(collection, fields, values, mode) do
    raw = row_values(values, fields)
    identity = Enum.map(collection.primary_key, &Map.fetch!(raw, Atom.to_string(&1)))

    visible_fields =
      if mode == :list do
        Enum.filter(fields, &(&1.name in collection.preview_fields))
      else
        fields
      end

    shown =
      Enum.reduce(visible_fields, %{}, fn field, acc ->
        value = Map.fetch!(raw, Atom.to_string(field.name))
        Map.put(acc, Atom.to_string(field.name), display_value(field, value, mode))
      end)

    interpretations =
      Enum.reduce(visible_fields, %{}, fn field, acc ->
        value = Map.fetch!(raw, Atom.to_string(field.name))

        case interpret(field, value) do
          nil -> acc
          interpretation -> Map.put(acc, Atom.to_string(field.name), interpretation)
        end
      end)

    %Row{
      id: encode_identity(collection, identity),
      values: shown,
      interpretations: interpretations
    }
  end

  defp row_values(values, fields) when is_list(values) and is_list(fields) do
    fields
    |> Enum.zip(values)
    |> Map.new(fn {field, value} -> {Atom.to_string(field.name), value} end)
  end

  defp cursor_values(row, fields),
    do: Enum.map(fields, &Map.fetch!(row, Atom.to_string(&1.name)))

  defp encode_identity(collection, values) do
    Jason.encode!(%{
      "v" => 1,
      "context" => Atom.to_string(collection.context),
      "collection" => Atom.to_string(collection.name),
      "values" => values
    })
    |> Base.url_encode64(padding: false)
  end

  defp display_value(%Field{mask: :iban}, value, :list), do: mask_iban(value)
  defp display_value(_field, value, _mode), do: value

  defp mask_iban(value) when is_binary(value) do
    compact = String.replace(value, " ", "")

    cond do
      String.length(compact) <= 4 -> String.duplicate("•", String.length(compact))
      String.length(compact) <= 8 -> "••••" <> String.slice(compact, -4, 4)
      true -> String.slice(compact, 0, 2) <> "••••••" <> String.slice(compact, -4, 4)
    end
  end

  defp mask_iban(value), do: value

  defp interpret(_field, nil), do: nil

  defp interpret(%Field{interpretation: :unix_ms}, value) when is_integer(value) do
    case DateTime.from_unix(value, :millisecond) do
      {:ok, datetime} ->
        %{
          encoding: :unix_ms,
          label: "UTC instant decoded from Unix milliseconds",
          value: DateTime.to_iso8601(datetime)
        }

      _ ->
        %{encoding: :unix_ms, label: "Unix-millisecond interpretation", value: "invalid"}
    end
  end

  defp interpret(%Field{interpretation: :unix_seconds}, value) when is_integer(value) do
    case DateTime.from_unix(value, :second) do
      {:ok, datetime} ->
        %{
          encoding: :unix_seconds,
          label: "UTC instant decoded from Unix seconds",
          value: DateTime.to_iso8601(datetime)
        }

      _ ->
        %{encoding: :unix_seconds, label: "Unix-second interpretation", value: "invalid"}
    end
  end

  defp interpret(%Field{interpretation: :iso8601}, value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} ->
        %{
          encoding: :iso8601,
          label: "Parsed ISO-8601 instant",
          value: DateTime.to_iso8601(datetime)
        }

      _ ->
        case NaiveDateTime.from_iso8601(value) do
          {:ok, datetime} ->
            %{
              encoding: :iso8601,
              label: "Parsed ISO-8601 local/offset-free time",
              value: NaiveDateTime.to_iso8601(datetime)
            }

          _ ->
            %{encoding: :iso8601, label: "ISO-8601 interpretation", value: "unparseable"}
        end
    end
  end

  defp interpret(%Field{interpretation: :sqlite_datetime}, value) when is_binary(value) do
    normalized = String.replace(value, " ", "T")

    case NaiveDateTime.from_iso8601(normalized) do
      {:ok, datetime} ->
        %{
          encoding: :sqlite_datetime,
          label: "Parsed SQLite UTC datetime (stored without Z)",
          value: NaiveDateTime.to_iso8601(datetime)
        }

      _ ->
        %{
          encoding: :sqlite_datetime,
          label: "SQLite datetime interpretation",
          value: "unparseable"
        }
    end
  end

  defp interpret(%Field{interpretation: :date}, value) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, date} ->
        %{encoding: :date, label: "Parsed calendar date", value: Date.to_iso8601(date)}

      _ ->
        %{encoding: :date, label: "Calendar-date interpretation", value: "unparseable"}
    end
  end

  defp interpret(%Field{interpretation: :boolean}, value) when value in [0, 1] do
    %{encoding: :sqlite_boolean, label: "SQLite integer boolean", value: to_string(value == 1)}
  end

  defp interpret(%Field{interpretation: :json}, value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} ->
        %{
          encoding: :json,
          label: "Pretty-printed JSON (stored raw value remains separate)",
          value: Jason.encode!(decoded, pretty: true)
        }

      _ ->
        %{
          encoding: :json,
          label: "JSON interpretation",
          value: "invalid; exact stored text shown above"
        }
    end
  end

  defp interpret(%Field{interpretation: :minor_units}, value),
    do: %{
      encoding: :minor_units,
      label: "Signed minor-unit interpretation",
      value: "#{value} minor units"
    }

  defp interpret(%Field{interpretation: :bytes}, value),
    do: %{encoding: :bytes, label: "Byte-count interpretation", value: "#{value} bytes"}

  defp interpret(%Field{interpretation: :sha256}, value),
    do: %{encoding: :sha256, label: "SHA-256 interpretation", value: digest_description(value)}

  defp interpret(%Field{interpretation: nil}, _value), do: nil
  defp interpret(%Field{interpretation: encoding}, _value), do: %{encoding: encoding}

  defp list_fields(collection, sort) do
    names = Enum.uniq(collection.preview_fields ++ collection.primary_key ++ [sort.name])

    Enum.map(names, fn name ->
      {:ok, field} = Catalog.field(collection, name)
      field
    end)
  end

  defp order_fields(collection, sort) do
    names = Enum.uniq([sort.name | collection.primary_key])

    Enum.map(names, fn name ->
      {:ok, field} = Catalog.field(collection, name)
      field
    end)
  end

  defp schema_drift(collection, rows) do
    actual =
      Map.new(rows, fn [_cid, name, type, _not_null, _default, primary_key] ->
        {name, %{type: String.upcase(type || ""), primary_key: primary_key}}
      end)

    missing =
      collection.fields
      |> Enum.map(&Atom.to_string(&1.name))
      |> Enum.reject(&Map.has_key?(actual, &1))

    type_mismatches =
      Enum.flat_map(collection.fields, fn field ->
        name = Atom.to_string(field.name)

        case actual[name] do
          nil ->
            []

          %{type: type} ->
            if type == expected_sql_type(field),
              do: [],
              else: [%{field: name, expected: expected_sql_type(field), actual: type}]
        end
      end)

    actual_primary_key =
      actual
      |> Enum.filter(fn {_name, info} -> info.primary_key > 0 end)
      |> Enum.sort_by(fn {_name, info} -> info.primary_key end)
      |> Enum.map(&elem(&1, 0))

    expected_primary_key = Enum.map(collection.primary_key, &Atom.to_string/1)

    %{}
    |> maybe_put(:missing, missing)
    |> maybe_put(:type_mismatches, type_mismatches)
    |> maybe_put(:primary_key_mismatch, actual_primary_key != expected_primary_key, %{
      expected: expected_primary_key,
      actual: actual_primary_key
    })
  end

  defp expected_sql_type(%Field{type: type}) when type in [:integer, :boolean], do: "INTEGER"
  defp expected_sql_type(%Field{type: :float}), do: "REAL"

  defp expected_sql_type(%Field{type: :timestamp, interpretation: :unix_ms}), do: "INTEGER"
  defp expected_sql_type(%Field{}), do: "TEXT"

  defp digest_description(value) when is_binary(value) and byte_size(value) == 64,
    do: "64-character hexadecimal digest"

  defp digest_description(_value), do: "unvalidated digest text"

  defp maybe_put(map, _key, []), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
  defp maybe_put(map, _key, false, _value), do: map
  defp maybe_put(map, key, true, value), do: Map.put(map, key, value)

  defp validate_identifiers(collection) do
    names = [collection.table | Enum.map(collection.fields, &Atom.to_string(&1.name))]

    if Enum.all?(names, &Regex.match?(~r/^[a-z][a-z0-9_]*$/, &1)),
      do: :ok,
      else: {:error, :invalid_catalog}
  end

  defp emit_schema_drift(collection, drift) do
    :telemetry.execute(
      [:mcp, :inspector, :schema_drift],
      %{issue_count: map_size(drift)},
      %{context: collection.context, collection: collection.name}
    )
  end

  defp fingerprint(filters, q) do
    filters
    |> Enum.sort()
    |> then(fn sorted -> :erlang.term_to_binary({sorted, q}) end)
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.url_encode64(padding: false)
  end

  defp option(opts, key) when is_list(opts), do: Keyword.get(opts, key)
  defp option(opts, key) when is_map(opts), do: fetch_either(opts, key)

  defp map_value(map, key), do: fetch_either(map, key)

  defp fetch_either(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp direction_sql(:asc), do: "ASC"
  defp direction_sql(:desc), do: "DESC"

  defp quote_field(%Field{name: name}), do: quote_identifier(Atom.to_string(name))
  defp quote_identifier(name), do: "\"" <> name <> "\""
end
