defmodule Mcp.Health.Whoop.JournalImport do
  @moduledoc """
  Import WHOOP Journal CSV exports into normalized cycle/day rows plus boolean
  child responses.

  The importer accepts the six-column WHOOP Journal shape, including localized
  headers, but rejects unrelated WHOOP CSVs. It is idempotent by file SHA-256
  and by stable cycle/question identities; missing questions are unknown rather
  than synthesized as false.
  """

  alias Mcp.Health.Whoop.JournalQuestions
  alias Mcp.Provider
  alias Mcp.Repos.Health, as: Repo

  @max_file_size 10 * 1024 * 1024

  @empty_counts %{
    rows_read: 0,
    rows_valid: 0,
    rows_invalid: 0,
    rows_duplicates: 0,
    rows_conflicts: 0,
    cycles_seen: 0,
    cycles_inserted: 0,
    cycles_updated: 0,
    cycles_unchanged: 0,
    questions_seen: 0,
    questions_inserted: 0,
    questions_updated: 0,
    questions_unchanged: 0,
    unmapped_questions: 0,
    repeated_file: 0
  }

  @doc "Import a bounded WHOOP Journal CSV file."
  def import_file(path, opts \\ []) when is_binary(path) do
    max_size = Keyword.get(opts, :max_size, @max_file_size)
    filename = import_filename(path, Keyword.get(opts, :filename))

    with {:ok, stat} <- File.stat(path),
         :ok <- check_size(stat.size, max_size),
         {:ok, contents} <- File.read(path) do
      sha = sha256(contents)

      case ledger_row(sha) do
        nil ->
          do_import(filename, contents, sha, stat.size)

        row ->
          {:ok, repeated_result(sha, stat.size, row)}
      end
    else
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "WHOOP Journal import capability/status, separate from WHOOP OAuth status."
  def status do
    last =
      Repo.query!(
        """
        SELECT sha256, filename, byte_size, rows_read, rows_valid, rows_invalid,
               rows_duplicates, rows_conflicts, cycles_inserted, cycles_updated,
               questions_inserted, questions_updated, unmapped_questions, imported_at
        FROM whoop_journal_import_files
        ORDER BY imported_at DESC
        LIMIT 1
        """,
        []
      )
      |> one_map()

    totals =
      Repo.query!(
        """
        SELECT
          (SELECT COUNT(*) FROM whoop_journal_cycles) AS stored_cycles,
          (SELECT COUNT(*) FROM whoop_journal_responses) AS stored_answers
        """,
        []
      )
      |> one_map()

    %{
      source_type: :file_import,
      configured: true,
      status_tracked: true,
      last_success_at: Provider.ms_to_s(last && last["imported_at"]),
      last_run_at: Provider.ms_to_s(last && last["imported_at"]),
      last_error: nil,
      stored_cycles: totals["stored_cycles"],
      stored_answers: totals["stored_answers"],
      last_import: normalize_status_row(last)
    }
  end

  defp do_import(filename, contents, sha, byte_size) do
    with {:ok, table} <- parse_csv(contents),
         {:ok, columns, data_rows} <- classify_table(table),
         prepared <- prepare_rows(data_rows, columns),
         :ok <- validate_prepared(data_rows, prepared),
         {:ok, result} <- persist(filename, byte_size, sha, prepared) do
      {:ok, result}
    end
  end

  defp repeated_result(sha, byte_size, row) do
    @empty_counts
    |> Map.merge(%{
      repeated_file: 1,
      file_sha256: sha,
      byte_size: byte_size,
      imported_at: row["imported_at"],
      previous_import: row
    })
  end

  defp import_filename(path, nil), do: Path.basename(path)

  defp import_filename(_path, filename) when is_binary(filename) do
    filename
    |> Path.basename()
    |> String.replace(~r/[\x00-\x1F\x7F]/u, "")
    |> String.slice(0, 255)
  end

  defp import_filename(path, _filename), do: Path.basename(path)

  defp validate_prepared([], _prepared), do: :ok
  defp validate_prepared(_rows, %{valid: []}), do: {:error, :no_valid_journal_rows}
  defp validate_prepared(_rows, _prepared), do: :ok

  defp check_size(size, max_size) when size <= max_size, do: :ok
  defp check_size(_size, _max_size), do: {:error, :file_too_large}

  defp parse_csv(binary) do
    binary = strip_bom(binary)

    case csv_rows(binary, [], [], "", :field) do
      {:ok, rows} -> {:ok, reject_trailing_blank(rows)}
      {:error, reason} -> {:error, {:invalid_csv, reason}}
    end
  end

  defp strip_bom(<<0xEF, 0xBB, 0xBF, rest::binary>>), do: rest
  defp strip_bom(binary), do: binary

  defp csv_rows(<<>>, _rows, _row, _field, :quoted),
    do: {:error, :unterminated_quote}

  defp csv_rows(<<>>, rows, row, field, _state),
    do: {:ok, Enum.reverse([Enum.reverse([field | row]) | rows])}

  defp csv_rows(<<"\"", rest::binary>>, rows, row, "", :field),
    do: csv_rows(rest, rows, row, "", :quoted)

  defp csv_rows(<<"\"\"", rest::binary>>, rows, row, field, :quoted),
    do: csv_rows(rest, rows, row, field <> "\"", :quoted)

  defp csv_rows(<<"\"", rest::binary>>, rows, row, field, :quoted),
    do: csv_rows(rest, rows, row, field, :after_quote)

  defp csv_rows(<<",", rest::binary>>, rows, row, field, state)
       when state in [:field, :after_quote],
       do: csv_rows(rest, rows, [field | row], "", :field)

  defp csv_rows(<<"\r\n", rest::binary>>, rows, row, field, state)
       when state in [:field, :after_quote],
       do: csv_rows(rest, [Enum.reverse([field | row]) | rows], [], "", :field)

  defp csv_rows(<<"\n", rest::binary>>, rows, row, field, state)
       when state in [:field, :after_quote],
       do: csv_rows(rest, [Enum.reverse([field | row]) | rows], [], "", :field)

  defp csv_rows(<<"\r", rest::binary>>, rows, row, field, state)
       when state in [:field, :after_quote],
       do: csv_rows(rest, [Enum.reverse([field | row]) | rows], [], "", :field)

  defp csv_rows(<<char::utf8, rest::binary>>, rows, row, field, :field),
    do: csv_rows(rest, rows, row, field <> <<char::utf8>>, :field)

  defp csv_rows(<<char::utf8, rest::binary>>, rows, row, field, :quoted),
    do: csv_rows(rest, rows, row, field <> <<char::utf8>>, :quoted)

  defp csv_rows(<<char::utf8, _rest::binary>>, _rows, _row, _field, :after_quote)
       when char not in [?,, ?\r, ?\n],
       do: {:error, :characters_after_quote}

  defp reject_trailing_blank([row]) when row == [""], do: []

  defp reject_trailing_blank(rows) do
    Enum.reject(rows, fn row -> Enum.all?(row, &(String.trim(&1) == "")) end)
  end

  defp classify_table([header | rows]) when length(header) == 6 do
    if Enum.any?(rows, &(length(&1) != 6)) do
      {:error, {:unsupported_shape, "WHOOP Journal CSV rows must all have six columns"}}
    else
      classify_columns(header, rows)
    end
  end

  defp classify_table(_),
    do: {:error, {:unsupported_shape, "WHOOP Journal CSV must have exactly six columns"}}

  defp classify_columns(header, rows) do
    indexes = 0..5 |> Enum.to_list()
    normalized_headers = Enum.map(header, &normalize_header/1)

    start_idx =
      header_match(normalized_headers, [:cycle_start, :start]) ||
        best_datetime_index(rows, indexes)

    end_idx =
      header_match(normalized_headers, [:cycle_end, :end]) ||
        best_datetime_index(rows, indexes -- [start_idx])

    answer_idx =
      header_match(normalized_headers, [:answer]) ||
        best_boolean_index(rows, indexes -- [start_idx, end_idx])

    tz_idx =
      header_match(normalized_headers, [:timezone]) ||
        best_offset_index(rows, indexes -- [start_idx, end_idx, answer_idx])

    question_idx =
      header_match(normalized_headers, [:question]) ||
        best_question_index(rows, indexes -- [start_idx, end_idx, answer_idx, tz_idx])

    note_idx =
      header_match(normalized_headers, [:note]) ||
        List.first(indexes -- [start_idx, end_idx, answer_idx, tz_idx, question_idx])

    columns = %{
      start: start_idx,
      end: end_idx,
      answer: answer_idx,
      timezone: tz_idx,
      question: question_idx,
      note: note_idx
    }

    if Enum.any?(Map.values(columns), &is_nil/1) or
         MapSet.size(MapSet.new(Map.values(columns))) != 6 do
      {:error,
       {:unsupported_shape, "WHOOP Journal CSV columns are not structurally recognizable"}}
    else
      {:ok, columns, rows}
    end
  end

  defp normalize_header(value) do
    value
    |> String.downcase()
    |> String.normalize(:nfd)
    |> String.replace(~r/[\p{Mn}]/u, "")
    |> String.replace(~r/[^a-z0-9]+/u, " ")
    |> String.trim()
  end

  defp header_match(headers, kinds) do
    Enum.find_index(headers, fn header ->
      Enum.any?(kinds, &header_kind?(header, &1))
    end)
  end

  defp header_kind?(header, :cycle_start),
    do:
      contains_any?(header, ~w(cycle zyklus)) and
        contains_any?(header, ~w(start begin beginn started))

  defp header_kind?(header, :cycle_end),
    do:
      contains_any?(header, ~w(cycle zyklus)) and
        contains_any?(header, ~w(end ende ended))

  defp header_kind?(header, :start), do: contains_any?(header, ~w(start begin beginn started))
  defp header_kind?(header, :end), do: contains_any?(header, ~w(end ende ended))

  defp header_kind?(header, :answer),
    do: contains_any?(header, ~w(answer antwort value wert response))

  defp header_kind?(header, :question), do: contains_any?(header, ~w(question frage prompt))

  defp header_kind?(header, :note),
    do: contains_any?(header, ~w(note notes notiz notizen kommentar))

  defp header_kind?(header, :timezone),
    do: contains_any?(header, ~w(timezone zeitzone offset utc gmt))

  defp contains_any?(header, words), do: Enum.any?(words, &String.contains?(header, &1))

  defp best_datetime_index(rows, indexes) do
    best_index(rows, indexes, fn value ->
      match?({:ok, _iso, _offset}, parse_datetime(value, nil))
    end)
  end

  defp best_boolean_index(rows, indexes) do
    best_index(rows, indexes, fn value -> match?({:ok, _}, parse_boolean(value)) end)
  end

  defp best_offset_index(rows, indexes) do
    best_index(rows, indexes, fn value -> match?({:ok, _}, parse_offset(value)) end)
  end

  defp best_question_index(rows, indexes) do
    Enum.find(indexes, fn idx ->
      rows
      |> Enum.map(&Enum.at(&1, idx, ""))
      |> Enum.reject(&(String.trim(&1) == ""))
      |> Enum.any?()
    end)
  end

  defp best_index(rows, indexes, predicate) do
    indexes
    |> Enum.map(fn idx ->
      score =
        rows
        |> Enum.map(&Enum.at(&1, idx, ""))
        |> Enum.reject(&(String.trim(&1) == ""))
        |> Enum.count(predicate)

      {idx, score}
    end)
    |> Enum.filter(fn {_idx, score} -> score > 0 end)
    |> Enum.max_by(fn {_idx, score} -> score end, fn -> nil end)
    |> case do
      {idx, _score} -> idx
      nil -> nil
    end
  end

  defp prepare_rows(rows, columns) do
    Enum.with_index(rows, 2)
    |> Enum.reduce(%{valid: [], invalid: 0, duplicates: 0, conflicts: 0}, fn {row, line}, acc ->
      case parse_row(row, columns, line) do
        {:ok, parsed} -> add_prepared(parsed, acc)
        {:error, _reason} -> %{acc | invalid: acc.invalid + 1}
      end
    end)
  end

  defp parse_row(row, columns, line) do
    offset_value = Enum.at(row, columns.timezone)

    with {:ok, offset_seconds} <- parse_offset(offset_value),
         {:ok, start_utc, start_offset} <-
           parse_datetime(Enum.at(row, columns.start), offset_seconds),
         effective_offset = offset_seconds || start_offset,
         {:ok, end_utc} <-
           parse_optional_datetime(Enum.at(row, columns.end), effective_offset),
         {:ok, answer} <- parse_boolean(Enum.at(row, columns.answer)),
         question when question != "" <- Enum.at(row, columns.question, "") |> String.trim() do
      note = normalize_note(Enum.at(row, columns.note, ""))
      {behavior_key, mapped?} = JournalQuestions.key(question)
      # WHOOP exports the active/current cycle with a blank end. The normalized
      # start instant is the durable cycle identity, so a later export can fill
      # in that end without creating a second cycle.
      source_cycle_key = sha256(start_utc)

      {:ok,
       %{
         line: line,
         source_cycle_key: source_cycle_key,
         cycle_start_at: start_utc,
         cycle_end_at: end_utc,
         timezone_offset_seconds: effective_offset,
         local_date: local_date(start_utc, end_utc, effective_offset),
         note: note,
         behavior_key: behavior_key,
         raw_question: question,
         answer: answer,
         mapped?: mapped?,
         exact_key:
           :erlang.term_to_binary(
             {source_cycle_key, start_utc, end_utc, offset_seconds, note, behavior_key, question,
              answer}
           )
       }}
    else
      _ -> {:error, :invalid_row}
    end
  end

  defp add_prepared(parsed, acc) do
    if Enum.any?(acc.valid, &(&1.exact_key == parsed.exact_key)) do
      %{acc | duplicates: acc.duplicates + 1}
    else
      conflicts? =
        Enum.any?(acc.valid, fn row ->
          row.source_cycle_key == parsed.source_cycle_key and
            ((row.note not in [nil, ""] and parsed.note not in [nil, ""] and
                row.note != parsed.note) or
               (row.behavior_key == parsed.behavior_key and row.answer != parsed.answer))
        end)

      if conflicts? do
        %{acc | conflicts: acc.conflicts + 1}
      else
        %{acc | valid: [parsed | acc.valid]}
      end
    end
  end

  defp parse_offset(value) when is_binary(value) do
    value = String.trim(value)

    cond do
      value == "" ->
        {:ok, nil}

      Regex.match?(~r/^[-+]?\d+$/, value) ->
        number = String.to_integer(value)
        if abs(number) <= 24, do: {:ok, number * 3600}, else: {:ok, number}

      true ->
        case Regex.run(~r/^(?:UTC|GMT)?\s*([+-])(\d{1,2})(?::?(\d{2}))?$/i, value) do
          [_, sign, hours, minutes] ->
            hours = String.to_integer(hours)
            minutes = String.to_integer(minutes || "0")

            if hours <= 23 and minutes <= 59 do
              offset = hours * 3600 + minutes * 60
              {:ok, if(sign == "-", do: -offset, else: offset)}
            else
              {:error, :invalid_timezone_offset}
            end

          _ ->
            {:error, :invalid_timezone_offset}
        end
    end
  end

  defp parse_offset(_), do: {:error, :invalid_timezone_offset}

  defp parse_datetime(value, fallback_offset) when is_binary(value) do
    value = String.trim(value)

    case DateTime.from_iso8601(value) do
      {:ok, dt, offset} ->
        {:ok, DateTime.to_iso8601(dt), offset}

      _ ->
        with {:ok, naive} <- parse_naive(value),
             offset when is_integer(offset) <- fallback_offset do
          utc =
            naive
            |> DateTime.from_naive!("Etc/UTC")
            |> DateTime.add(-offset, :second)
            |> DateTime.to_iso8601()

          {:ok, utc, offset}
        else
          _ -> {:error, :invalid_datetime}
        end
    end
  end

  defp parse_datetime(_, _), do: {:error, :invalid_datetime}

  defp parse_optional_datetime(value, _fallback_offset)
       when value in [nil, ""],
       do: {:ok, nil}

  defp parse_optional_datetime(value, fallback_offset) when is_binary(value) do
    case String.trim(value) do
      "" ->
        {:ok, nil}

      trimmed ->
        case parse_datetime(trimmed, fallback_offset) do
          {:ok, iso, _offset} -> {:ok, iso}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp parse_optional_datetime(_, _), do: {:error, :invalid_datetime}

  defp parse_naive(value) do
    candidates =
      [value, String.replace(value, " ", "T")]
      |> Enum.uniq()

    Enum.find_value(candidates, {:error, :invalid_datetime}, fn candidate ->
      case NaiveDateTime.from_iso8601(candidate) do
        {:ok, naive} -> {:ok, naive}
        _ -> nil
      end
    end)
  end

  defp parse_boolean(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      v when v in ["true", "yes", "ja", "wahr", "1", "y", "j"] -> {:ok, 1}
      v when v in ["false", "no", "nein", "falsch", "0", "n"] -> {:ok, 0}
      _ -> {:error, :invalid_boolean}
    end
  end

  defp parse_boolean(_), do: {:error, :invalid_boolean}

  defp normalize_note(value) do
    case String.trim(value || "") do
      "" -> nil
      note -> note
    end
  end

  defp local_date(start_utc, end_utc, offset_seconds) when is_integer(offset_seconds) do
    if end_utc do
      onset_wake_date(end_utc, offset_seconds, :wake_before_onset)
    else
      onset_wake_date(start_utc, offset_seconds, :wake_after_onset)
    end
  end

  defp local_date(start_utc, end_utc, _offset_seconds) do
    cycle = %{"start" => start_utc, "end" => end_utc}
    Mcp.Health.Whoop.WakeDate.from_payload(cycle, nil, Mcp.Health.tz())
  end

  defp onset_wake_date(iso, offset_seconds, relation) do
    {:ok, dt, _offset} = DateTime.from_iso8601(iso)
    local = DateTime.add(dt, offset_seconds, :second)

    shift =
      case {relation, local.hour >= 12} do
        {:wake_before_onset, true} -> 0
        {:wake_before_onset, false} -> -1
        {:wake_after_onset, true} -> 1
        {:wake_after_onset, false} -> 0
      end

    local
    |> DateTime.to_date()
    |> Date.add(shift)
    |> Date.to_iso8601()
  end

  defp persist(filename, byte_size, sha, prepared) do
    rows = Enum.reverse(prepared.valid)

    case Repo.transaction(
           fn ->
             case ledger_row(sha) do
               nil ->
                 counted =
                   Enum.reduce(rows, @empty_counts, fn row, counts ->
                     {cycle_id, cycle_op} = upsert_cycle(row)
                     response_op = upsert_response(cycle_id, row)

                     counts
                     |> inc(:rows_valid)
                     |> inc_cycle(cycle_op)
                     |> inc_response(response_op)
                     |> maybe_inc_unmapped(row)
                   end)

                 counted =
                   counted
                   |> Map.put(
                     :rows_read,
                     length(rows) + prepared.invalid + prepared.duplicates + prepared.conflicts
                   )
                   |> Map.put(:rows_invalid, prepared.invalid)
                   |> Map.put(:rows_duplicates, prepared.duplicates)
                   |> Map.put(:rows_conflicts, prepared.conflicts)
                   |> Map.put(:cycles_seen, cycle_seen_count(rows))
                   |> Map.put(:questions_seen, question_seen_count(rows))
                   |> Map.put(:file_sha256, sha)
                   |> Map.put(:byte_size, byte_size)

                 insert_ledger(filename, sha, counted)
                 {:imported, counted}

               row ->
                 {:repeated, row}
             end
           end,
           mode: :immediate
         ) do
      {:ok, {:imported, result}} -> {:ok, result}
      {:ok, {:repeated, row}} -> {:ok, repeated_result(sha, byte_size, row)}
      {:error, reason} -> {:error, {:database_error, reason}}
    end
  end

  defp upsert_cycle(row) do
    existing =
      Repo.query!(
        """
        SELECT id, cycle_start_at, cycle_end_at, timezone_offset_seconds, local_date, note
        FROM whoop_journal_cycles
        WHERE source_cycle_key = ?
        """,
        [row.source_cycle_key]
      )
      |> one_map()

    cond do
      existing == nil ->
        %{rows: [[id]]} =
          Repo.query!(
            """
            INSERT INTO whoop_journal_cycles
              (source_cycle_key, cycle_start_at, cycle_end_at, timezone_offset_seconds, local_date, note)
            VALUES (?, ?, ?, ?, ?, ?)
            RETURNING id
            """,
            [
              row.source_cycle_key,
              row.cycle_start_at,
              row.cycle_end_at,
              row.timezone_offset_seconds,
              row.local_date,
              row.note
            ]
          )

        {id, :inserted}

      true ->
        desired = desired_cycle(existing, row)

        if cycle_changed?(existing, desired) do
          Repo.query!(
            """
            UPDATE whoop_journal_cycles
            SET cycle_start_at = ?, cycle_end_at = ?, timezone_offset_seconds = ?,
                local_date = ?, note = ?, updated_at = CAST(unixepoch('subsec') * 1000 AS INTEGER)
            WHERE id = ?
            """,
            [
              row.cycle_start_at,
              desired.cycle_end_at,
              desired.timezone_offset_seconds,
              desired.local_date,
              desired.note,
              existing["id"]
            ]
          )

          {existing["id"], :updated}
        else
          {existing["id"], :unchanged}
        end
    end
  end

  defp desired_cycle(existing, row) do
    %{
      cycle_end_at: row.cycle_end_at || existing["cycle_end_at"],
      timezone_offset_seconds: row.timezone_offset_seconds || existing["timezone_offset_seconds"],
      local_date:
        if(row.cycle_end_at || is_nil(existing["cycle_end_at"]),
          do: row.local_date,
          else: existing["local_date"]
        ),
      note: row.note || existing["note"]
    }
  end

  defp cycle_changed?(existing, desired) do
    existing["cycle_end_at"] != desired.cycle_end_at or
      existing["timezone_offset_seconds"] != desired.timezone_offset_seconds or
      existing["local_date"] != desired.local_date or
      existing["note"] != desired.note
  end

  defp upsert_response(cycle_id, row) do
    existing =
      Repo.query!(
        """
        SELECT id, raw_question, answer
        FROM whoop_journal_responses
        WHERE cycle_id = ? AND behavior_key = ?
        """,
        [cycle_id, row.behavior_key]
      )
      |> one_map()

    cond do
      existing == nil ->
        Repo.query!(
          """
          INSERT INTO whoop_journal_responses (cycle_id, behavior_key, raw_question, answer)
          VALUES (?, ?, ?, ?)
          """,
          [cycle_id, row.behavior_key, row.raw_question, row.answer]
        )

        :inserted

      existing["raw_question"] != row.raw_question or existing["answer"] != row.answer ->
        Repo.query!(
          """
          UPDATE whoop_journal_responses
          SET raw_question = ?, answer = ?, updated_at = CAST(unixepoch('subsec') * 1000 AS INTEGER)
          WHERE id = ?
          """,
          [row.raw_question, row.answer, existing["id"]]
        )

        :updated

      true ->
        :unchanged
    end
  end

  defp insert_ledger(filename, sha, counts) do
    Repo.query!(
      """
      INSERT INTO whoop_journal_import_files
        (sha256, filename, byte_size, rows_read, rows_valid, rows_invalid,
         rows_duplicates, rows_conflicts, cycles_inserted, cycles_updated,
         questions_inserted, questions_updated, unmapped_questions)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      """,
      [
        sha,
        filename,
        counts.byte_size,
        counts.rows_read,
        counts.rows_valid,
        counts.rows_invalid,
        counts.rows_duplicates,
        counts.rows_conflicts,
        counts.cycles_inserted,
        counts.cycles_updated,
        counts.questions_inserted,
        counts.questions_updated,
        counts.unmapped_questions
      ]
    )
  end

  defp inc(counts, key), do: Map.update!(counts, key, &(&1 + 1))

  defp inc_cycle(counts, :inserted), do: counts |> inc(:cycles_inserted)
  defp inc_cycle(counts, :updated), do: counts |> inc(:cycles_updated)
  defp inc_cycle(counts, :unchanged), do: counts |> inc(:cycles_unchanged)

  defp inc_response(counts, :inserted), do: counts |> inc(:questions_inserted)
  defp inc_response(counts, :updated), do: counts |> inc(:questions_updated)
  defp inc_response(counts, :unchanged), do: counts |> inc(:questions_unchanged)

  defp maybe_inc_unmapped(counts, %{mapped?: false}), do: inc(counts, :unmapped_questions)
  defp maybe_inc_unmapped(counts, _row), do: counts

  defp cycle_seen_count(rows),
    do: rows |> Enum.map(& &1.source_cycle_key) |> Enum.uniq() |> length()

  defp question_seen_count(rows),
    do: rows |> Enum.map(&{&1.source_cycle_key, &1.behavior_key}) |> Enum.uniq() |> length()

  defp ledger_row(sha) do
    Repo.query!(
      """
      SELECT sha256, filename, byte_size, rows_read, rows_valid, rows_invalid,
             rows_duplicates, rows_conflicts, cycles_inserted, cycles_updated,
             questions_inserted, questions_updated, unmapped_questions, imported_at
      FROM whoop_journal_import_files
      WHERE sha256 = ?
      """,
      [sha]
    )
    |> one_map()
  end

  defp normalize_status_row(nil), do: nil

  defp normalize_status_row(row) do
    Map.update!(row, "imported_at", &Provider.ms_to_s/1)
  end

  defp one_map(%{columns: _columns, rows: []}), do: nil

  defp one_map(%{columns: columns, rows: [row | _]}) do
    columns
    |> Enum.zip(row)
    |> Map.new()
  end

  defp sha256(value), do: :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)
end
