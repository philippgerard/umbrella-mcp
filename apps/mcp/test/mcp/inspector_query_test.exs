defmodule Mcp.InspectorQueryTest do
  use ExUnit.Case, async: false

  alias Exqlite.Sqlite3
  alias Mcp.Inspector
  alias Mcp.Inspector.{Catalog, Connection, Query}

  test "every declaration matches the cumulative migrated test schemas" do
    for collection <- Catalog.all() do
      database = Application.fetch_env!(:mcp, collection.repo) |> Keyword.fetch!(:database)

      assert :ok = Query.validate_database(collection, database),
             "schema mismatch for #{collection.context}.#{collection.name}"

      assert {:ok, %Mcp.Inspector.Page{}} = Query.list(collection, %{}, database),
             "default SELECT failed for #{collection.context}.#{collection.name}"
    end
  end

  test "schema validation ignores extra columns but fails closed on missing or mistyped fields" do
    good =
      database!(
        "CREATE TABLE document_tags (id INTEGER PRIMARY KEY, document_id INTEGER NOT NULL, tag TEXT NOT NULL, future_column TEXT)"
      )

    missing =
      database!(
        "CREATE TABLE document_tags (id INTEGER PRIMARY KEY, document_id INTEGER NOT NULL)"
      )

    mistyped =
      database!(
        "CREATE TABLE document_tags (id TEXT PRIMARY KEY, document_id INTEGER NOT NULL, tag TEXT NOT NULL)"
      )

    {:ok, collection} = Catalog.fetch(:documents, :tags)

    assert :ok = Query.validate_database(collection, good)

    assert {:error, {:schema_drift, %{missing: ["tag"]}}} =
             Query.validate_database(collection, missing)

    assert {:error, {:schema_drift, drift}} = Query.validate_database(collection, mistyped)
    assert [%{field: "id", expected: "INTEGER", actual: "TEXT"}] = drift.type_mismatches
  end

  test "generated filters bind values and reject identifier injection without changing the store" do
    path =
      database!("""
      CREATE TABLE document_tags (id INTEGER PRIMARY KEY, document_id INTEGER NOT NULL, tag TEXT NOT NULL);
      INSERT INTO document_tags (id, document_id, tag) VALUES (1, 10, 'safe');
      INSERT INTO document_tags (id, document_id, tag) VALUES (2, 10, 'x'' OR 1=1 --');
      """)

    point_repo(Mcp.Repos.Documents, path)

    assert {:ok, page} =
             Inspector.list_rows(:documents, :tags, %{
               filters: %{"tag" => %{"op" => "exact", "value" => "x' OR 1=1 --"}}
             })

    assert [%{"id" => 2, "tag" => "x' OR 1=1 --"}] =
             Enum.map(page.rows, & &1.values)

    assert {:error, :invalid_sort} =
             Inspector.list_rows(:documents, :tags, %{sort: "id; DROP TABLE document_tags"})

    assert {:error, :invalid_filter} =
             Inspector.list_rows(:documents, :tags, %{
               filters: %{"tag\" OR 1=1 --" => "anything"}
             })

    assert 2 == scalar(path, "SELECT count(*) FROM document_tags")
  end

  test "the independent SQLite handle enforces read-only mode" do
    path =
      database!("""
      CREATE TABLE document_tags (id INTEGER PRIMARY KEY, document_id INTEGER NOT NULL, tag TEXT NOT NULL);
      INSERT INTO document_tags VALUES (1, 10, 'kept');
      """)

    assert {:error, _reason} =
             Connection.run(path, fn connection ->
               Sqlite3.execute(connection, "DELETE FROM document_tags")
             end)

    assert 1 == scalar(path, "SELECT count(*) FROM document_tags")
  end

  test "opaque keyset cursors remain stable across concurrent inserts" do
    values =
      1..120
      |> Enum.map_join(",", fn id -> "(#{id}, #{div(id, 10) + 1}, 'tag-#{id}')" end)

    path =
      database!("""
      CREATE TABLE document_tags (id INTEGER PRIMARY KEY, document_id INTEGER NOT NULL, tag TEXT NOT NULL);
      INSERT INTO document_tags (id, document_id, tag) VALUES #{values};
      """)

    point_repo(Mcp.Repos.Documents, path)

    assert {:ok, first} = Inspector.list_rows(:documents, :tags, %{})
    assert Enum.map(first.rows, & &1.values["id"]) == Enum.to_list(120..71//-1)
    assert is_binary(first.next_cursor)

    write!(path, "INSERT INTO document_tags VALUES (121, 13, 'newer')")

    assert {:ok, second} =
             Inspector.list_rows(:documents, :tags, %{cursor: first.next_cursor})

    assert Enum.map(second.rows, & &1.values["id"]) == Enum.to_list(70..21//-1)
    refute Enum.any?(second.rows, &(&1.values["id"] == 121))

    assert {:ok, third} =
             Inspector.list_rows(:documents, :tags, %{cursor: second.next_cursor})

    assert Enum.map(third.rows, & &1.values["id"]) == Enum.to_list(20..1//-1)
    assert third.next_cursor == nil

    assert {:error, :invalid_cursor} =
             Inspector.list_rows(:documents, :tags, %{
               cursor: first.next_cursor,
               filters: %{"tag" => %{"op" => "contains", "value" => "tag"}}
             })

    forged =
      first.next_cursor
      |> Base.url_decode64!(padding: false)
      |> Jason.decode!()
      |> Map.put("values", [%{"unsupported" => "bind type"}])
      |> Jason.encode!()
      |> Base.url_encode64(padding: false)

    assert {:error, :invalid_cursor} =
             Inspector.list_rows(:documents, :tags, %{cursor: forged})
  end

  test "keyset pagination handles nullable sorts and composite primary keys" do
    dated =
      1..30
      |> Enum.map(fn id -> transaction_value(id, "'2026-07-01'") end)

    undated =
      31..60
      |> Enum.map(fn id -> transaction_value(id, "NULL") end)

    path =
      database!("""
      CREATE TABLE transactions (
        account_uid TEXT NOT NULL,
        entry_reference TEXT NOT NULL,
        booking_date TEXT,
        value_date TEXT,
        amount_cents INTEGER NOT NULL,
        currency TEXT NOT NULL,
        status TEXT NOT NULL,
        creditor_name TEXT,
        debtor_name TEXT,
        remittance_info TEXT,
        raw_json TEXT NOT NULL,
        fetched_at TEXT NOT NULL,
        merchant_canonical TEXT,
        PRIMARY KEY (account_uid, entry_reference)
      );
      INSERT INTO transactions VALUES #{Enum.join(dated ++ undated, ",")};
      """)

    point_repo(Mcp.Repos.Bank, path)

    assert {:ok, first} =
             Inspector.list_rows(:bank, :transactions, %{sort: "booking_date"})

    assert length(first.rows) == 50
    assert hd(first.rows).values["entry_reference"] == "e030"
    assert List.last(first.rows).values["entry_reference"] == "e041"

    assert {:ok, second} =
             Inspector.list_rows(:bank, :transactions, %{
               sort: "booking_date",
               cursor: first.next_cursor
             })

    assert Enum.map(second.rows, & &1.values["entry_reference"]) ==
             Enum.map(40..31//-1, &"e#{String.pad_leading(Integer.to_string(&1), 3, "0")}")

    assert second.next_cursor == nil

    assert {:ok, detail} = Inspector.get_row(:bank, :transactions, hd(first.rows).id)
    assert detail.values["account_uid"] == "acc"
    assert detail.values["entry_reference"] == "e030"
    assert detail.values["raw_json"] == "{}"
  end

  test "list omits lazy OCR text and detail returns the exact escaped-as-data value" do
    stored = "<script>alert('stored')</script> **OCR**"

    path =
      database!(
        "CREATE TABLE document_pages (id INTEGER PRIMARY KEY, document_id INTEGER NOT NULL, page_no INTEGER NOT NULL, markdown TEXT NOT NULL)"
      )

    insert!(path, "INSERT INTO document_pages VALUES (?, ?, ?, ?)", [1, 42, 1, stored])
    point_repo(Mcp.Repos.Documents, path)

    assert {:ok, page} = Inspector.list_rows(:documents, :ocr_pages, %{})
    assert [listed] = page.rows
    refute Map.has_key?(listed.values, "markdown")

    assert {:ok, detail} = Inspector.get_row(:documents, :ocr_pages, listed.id)
    assert detail.values["markdown"] == stored
    assert detail.values["document_id"] == 42
  end

  test "IBAN is masked in lists and exact only in expanded detail" do
    path =
      database!("""
      CREATE TABLE accounts (
        uid TEXT PRIMARY KEY,
        session_id TEXT NOT NULL,
        iban TEXT,
        name TEXT,
        currency TEXT,
        cash_account_type TEXT,
        product TEXT,
        label TEXT
      );
      INSERT INTO accounts VALUES ('acc-1', 'hidden-consent', 'DE02120300000000202051', 'Checking', 'EUR', 'CACC', 'Current', 'Main');
      """)

    point_repo(Mcp.Repos.Bank, path)

    assert {:ok, page} = Inspector.list_rows(:bank, :accounts, %{})
    assert [listed] = page.rows
    assert listed.values["iban"] == "DE••••••2051"
    refute Map.has_key?(listed.values, "session_id")

    assert {:ok, detail} = Inspector.get_row(:bank, :accounts, listed.id)
    assert detail.values["iban"] == "DE02120300000000202051"
    refute Map.has_key?(detail.values, "session_id")
  end

  test "raw booleans remain integers with a separate interpretation" do
    path =
      database!("""
      CREATE TABLE verify_verdicts (
        id INTEGER PRIMARY KEY,
        entry_id INTEGER,
        item_label TEXT,
        db_label TEXT,
        db_source TEXT,
        consistent INTEGER NOT NULL,
        corrected INTEGER NOT NULL,
        reason TEXT,
        model TEXT,
        created_at INTEGER NOT NULL
      );
      INSERT INTO verify_verdicts VALUES (1, 9, 'Apple', 'Apple', 'ciqual', 1, 0, NULL, 'model', 1784000000000);
      """)

    point_repo(Mcp.Repos.Food, path)

    assert {:ok, page} = Inspector.list_rows(:food, :verification_verdicts, %{})
    assert [row] = page.rows
    assert row.values["consistent"] == 1
    assert row.values["corrected"] == 0
    assert row.values["created_at"] == 1_784_000_000_000
    assert row.interpretations["consistent"].value == "true"
    assert row.interpretations["corrected"].value == "false"
    assert row.interpretations["created_at"].encoding == :unix_ms

    assert {:ok, detail} = Inspector.get_row(:food, :verification_verdicts, row.id)
    assert detail.values["created_at"] == 1_784_000_000_000
    assert detail.values["reason"] == nil
  end

  test "Unix-second fields stay exact and decode separately from Unix milliseconds" do
    {:ok, collection} = Catalog.fetch(:music, :scrobbles)
    path = declared_database!(collection)
    raw_payload = ~s({"artist":"stored","unsafe":"<script>marker</script>"})

    insert!(
      path,
      "INSERT INTO scrobbles (id, scrobbled_at_uts, raw_payload) VALUES (?, ?, ?)",
      [1, 1_700_000_000, raw_payload]
    )

    point_repo(Mcp.Repos.Music, path)

    assert {:ok, page} = Inspector.list_rows(:music, :scrobbles, %{})
    assert [row] = page.rows
    refute Map.has_key?(row.values, "scrobbled_at_uts")
    refute Map.has_key?(row.values, "raw_payload")

    assert {:ok, detail} = Inspector.get_row(:music, :scrobbles, row.id)
    assert detail.values["scrobbled_at_uts"] == 1_700_000_000
    assert detail.interpretations["scrobbled_at_uts"].encoding == :unix_seconds
    assert detail.interpretations["scrobbled_at_uts"].value == "2023-11-14T22:13:20Z"
    assert detail.values["raw_payload"] == raw_payload
    assert detail.interpretations["raw_payload"].encoding == :json
    assert detail.interpretations["raw_payload"].value =~ "<script>marker</script>"
  end

  test "observation lists compare raw and canonical evidence while deferring long detail" do
    {:ok, collection} = Catalog.fetch(:health, :symptoms)
    path = declared_database!(collection)

    insert!(
      path,
      """
      INSERT INTO symptom_observations
        (id, observed_at, symptom, canonical_symptom, review_status, evidence_kind,
         normalization_status, normalization_attempted_at, notes, normalization_reason)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      """,
      [
        1,
        "2026-07-15T10:00:00Z",
        "tight chest",
        "chest tightness",
        "unconfirmed",
        "observed",
        "proposed",
        1_700_000_000,
        "line one\n<script>stored note</script>",
        "model suggestion requires owner review"
      ]
    )

    point_repo(Mcp.Repos.Health, path)

    assert {:ok, page} = Inspector.list_rows(:health, :symptoms, %{})
    assert [row] = page.rows
    assert row.values["symptom"] == "tight chest"
    assert row.values["canonical_symptom"] == "chest tightness"
    refute Map.has_key?(row.values, "notes")
    refute Map.has_key?(row.values, "normalization_reason")

    assert {:ok, detail} = Inspector.get_row(:health, :symptoms, row.id)
    assert detail.values["notes"] == "line one\n<script>stored note</script>"
    assert detail.values["normalization_reason"] == "model suggestion requires owner review"
    assert detail.interpretations["normalization_attempted_at"].encoding == :unix_seconds

    assert detail.interpretations["normalization_attempted_at"].value ==
             "2023-11-14T22:13:20Z"
  end

  test "long SQLite work is interrupted at the configured timeout" do
    path = database!("CREATE TABLE probe (id INTEGER PRIMARY KEY)")

    assert {:error, :query_timeout} =
             Connection.run(
               path,
               fn connection ->
                 Connection.query(connection, """
                 WITH RECURSIVE counter(value) AS (
                   SELECT 1
                   UNION ALL
                   SELECT value + 1 FROM counter WHERE value < 1000000000
                 )
                 SELECT sum(value) FROM counter
                 """)
               end,
               timeout: 100
             )
  end

  test "query telemetry contains operation metadata but no row or filter content" do
    path =
      database!("""
      CREATE TABLE document_tags (id INTEGER PRIMARY KEY, document_id INTEGER NOT NULL, tag TEXT NOT NULL);
      INSERT INTO document_tags VALUES (1, 1, 'private-filter-value');
      """)

    point_repo(Mcp.Repos.Documents, path)
    handler = "inspector-query-test-#{System.unique_integer([:positive])}"
    test_pid = self()

    :ok =
      :telemetry.attach(
        handler,
        [:mcp, :inspector, :query],
        fn event, measurements, metadata, _config ->
          send(test_pid, {:telemetry, event, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, _page} =
             Inspector.list_rows(:documents, :tags, %{
               filters: %{"tag" => "private-filter-value"}
             })

    assert_receive {:telemetry, [:mcp, :inspector, :query], measurements, metadata}
    assert measurements.row_count == 1
    assert is_integer(measurements.duration)

    assert metadata == %{
             context: :documents,
             collection: :tags,
             operation: :list,
             outcome: :ok
           }

    refute inspect({measurements, metadata}) =~ "private-filter-value"
  end

  defp database!(sql) do
    path =
      Path.join(
        System.tmp_dir!(),
        "mcp_inspector_#{System.unique_integer([:positive, :monotonic])}.db"
      )

    {:ok, connection} = Sqlite3.open(path)
    :ok = Sqlite3.execute(connection, sql)
    :ok = Sqlite3.close(connection)
    on_exit(fn -> File.rm(path) end)
    path
  end

  defp declared_database!(collection) do
    primary_key = MapSet.new(collection.primary_key)
    inline_primary_key? = MapSet.size(primary_key) == 1

    columns =
      Enum.map(collection.fields, fn field ->
        name = Atom.to_string(field.name)

        suffix =
          if inline_primary_key? and MapSet.member?(primary_key, field.name),
            do: " PRIMARY KEY",
            else: ""

        "#{name} #{declared_sql_type(field)}#{suffix}"
      end)

    primary_key_clause =
      if inline_primary_key? do
        []
      else
        ["PRIMARY KEY (#{Enum.map_join(collection.primary_key, ", ", &Atom.to_string/1)})"]
      end

    database!(
      "CREATE TABLE #{collection.table} (#{Enum.join(columns ++ primary_key_clause, ", ")})"
    )
  end

  defp declared_sql_type(%{type: type}) when type in [:integer, :boolean], do: "INTEGER"
  defp declared_sql_type(%{type: :float}), do: "REAL"
  defp declared_sql_type(%{type: :timestamp, interpretation: :unix_ms}), do: "INTEGER"
  defp declared_sql_type(_field), do: "TEXT"

  defp point_repo(repo, path) do
    previous = Application.get_env(:mcp, repo, [])
    Application.put_env(:mcp, repo, Keyword.put(previous, :database, path))
    on_exit(fn -> Application.put_env(:mcp, repo, previous) end)
  end

  defp scalar(path, sql) do
    {:ok, connection} = Sqlite3.open(path, mode: :readonly)
    {:ok, statement} = Sqlite3.prepare(connection, sql)
    {:ok, [[value]]} = Sqlite3.fetch_all(connection, statement)
    :ok = Sqlite3.release(connection, statement)
    :ok = Sqlite3.close(connection)
    value
  end

  defp write!(path, sql) do
    {:ok, connection} = Sqlite3.open(path)
    :ok = Sqlite3.execute(connection, sql)
    :ok = Sqlite3.close(connection)
  end

  defp insert!(path, sql, args) do
    {:ok, connection} = Sqlite3.open(path)
    {:ok, statement} = Sqlite3.prepare(connection, sql)
    :ok = Sqlite3.bind(statement, args)
    :done = Sqlite3.step(connection, statement)
    :ok = Sqlite3.release(connection, statement)
    :ok = Sqlite3.close(connection)
  end

  defp transaction_value(id, booking_date) do
    reference = "e#{String.pad_leading(Integer.to_string(id), 3, "0")}"

    "('acc', '#{reference}', #{booking_date}, NULL, -#{id}, 'EUR', 'booked', NULL, NULL, NULL, '{}', '2026-07-14T00:00:00Z', NULL)"
  end
end
