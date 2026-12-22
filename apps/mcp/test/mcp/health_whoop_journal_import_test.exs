defmodule Mcp.Health.Whoop.JournalImportTest do
  use ExUnit.Case, async: false
  import Ecto.Query

  alias Mcp.Health.Provider
  alias Mcp.Health.Whoop.JournalImport
  alias Mcp.Health.Whoop.JournalQuestions
  alias Mcp.Repos.Health, as: Repo

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)

    dir =
      Path.join(System.tmp_dir!(), "whoop-journal-import-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, dir: dir}
  end

  test "imports localized six-column WHOOP Journal rows and stores notes once", %{dir: dir} do
    path =
      write_csv(dir, "journal.csv", [
        [
          "Startzeit des Zyklus",
          "Endzeit des Zyklus",
          "Zeitzone des Zyklus",
          "Fragetext",
          "Beantwortet mit Ja",
          "Anmerkungen"
        ],
        [
          "2026-07-18T22:30:00+02:00",
          "2026-07-19T21:15:00+02:00",
          "UTC+02:00",
          "Alkohol konsumiert?",
          "false",
          "freie Notiz, mit Komma"
        ],
        [
          "2026-07-18T22:30:00+02:00",
          "2026-07-19T21:15:00+02:00",
          "UTC+02:00",
          "Genug Wasser getrunken?",
          "true",
          "freie Notiz, mit Komma"
        ],
        [
          "2026-07-18T22:30:00+02:00",
          "2026-07-19T21:15:00+02:00",
          "UTC+02:00",
          "Genug Wasser getrunken?",
          "true",
          "freie Notiz, mit Komma"
        ],
        [
          "2026-07-19T23:00:00+02:00",
          "2026-07-20T21:30:00+02:00",
          "UTC+02:00",
          "Eigenes Verhalten?",
          "true",
          ""
        ]
      ])

    assert {:ok, result} = JournalImport.import_file(path)
    assert result.rows_read == 4
    assert result.rows_valid == 3
    assert result.rows_duplicates == 1
    assert result.rows_invalid == 0
    assert result.rows_conflicts == 0
    assert result.cycles_seen == 2
    assert result.cycles_inserted == 2
    assert result.questions_inserted == 3
    assert result.unmapped_questions == 1

    cycles =
      Repo.all(
        from(c in "whoop_journal_cycles",
          order_by: c.local_date,
          select: map(c, [:local_date, :note, :timezone_offset_seconds])
        )
      )

    assert cycles == [
             %{
               local_date: "2026-07-19",
               note: "freie Notiz, mit Komma",
               timezone_offset_seconds: 7200
             },
             %{local_date: "2026-07-20", note: nil, timezone_offset_seconds: 7200}
           ]

    responses =
      Repo.all(
        from(r in "whoop_journal_responses",
          order_by: r.behavior_key,
          select: map(r, [:behavior_key, :raw_question, :answer])
        )
      )

    assert %{behavior_key: "alcohol_consumed", raw_question: "Alkohol konsumiert?", answer: 0} in responses

    assert %{behavior_key: "enough_water", raw_question: "Genug Wasser getrunken?", answer: 1} in responses

    assert Enum.any?(
             responses,
             &match?(
               %{behavior_key: "unmapped:" <> _, raw_question: "Eigenes Verhalten?", answer: 1},
               &1
             )
           )

    assert %{
             journal_import: %{
               source_type: :file_import,
               last_success_at: ts,
               stored_cycles: 2,
               stored_answers: 3
             }
           } = Provider.source(:whoop)

    assert is_integer(ts)
    refute Provider.source(:whoop).connected
  end

  test "maps the supported German journal questions while preserving unknowns" do
    expected = [
      {"Alkohol konsumiert?", "alcohol_consumed"},
      {"Cardio in Zone 2 gemacht?", "zone_2_cardio"},
      {"Das Gefühl gehabt, ein erfülltes Sozialleben zu haben?", "fulfilled_social_life"},
      {"Eine kalte Dusche genommen?", "cold_shower"},
      {"Eiweiß eingenommen?", "protein_intake"},
      {"Genug Wasser getrunken?", "enough_water"},
      {"Hast du Müdigkeit erlebt?", "fatigue"},
      {"Hast du Stress in einer Beziehung erlebt?", "relationship_stress"},
      {"Hast du eine Sauna benutzt?", "sauna"},
      {"Koffein konsumiert?", "caffeine_consumed"},
      {"Kurz vor dem Schlafengehen noch etwas gegessen?", "late_meal"},
      {"Meditiert?", "meditation"},
      {"Rotlichttherapie erhalten?", "red_light_therapy"},
      {"Zeit im Freien verbracht?", "outdoor_time"}
    ]

    for {question, key} <- expected do
      assert JournalQuestions.key(question) == {key, true}
    end

    assert {"unmapped:" <> hash, false} = JournalQuestions.key("Eine neue WHOOP-Frage?")
    assert byte_size(hash) == 16
    assert JournalQuestions.key(" Eine neue WHOOP-Frage! ") == {"unmapped:" <> hash, false}
  end

  test "a later export fills a blank cycle end without duplicating the cycle", %{dir: dir} do
    first =
      write_csv(dir, "open-cycle.csv", [
        ["Cycle Start", "Cycle End", "Question", "Answer", "Note", "Timezone Offset"],
        [
          "2026-07-19T23:00:00+02:00",
          "",
          "Meditiert?",
          "true",
          "",
          "+02:00"
        ]
      ])

    second =
      write_csv(dir, "closed-cycle.csv", [
        ["Cycle Start", "Cycle End", "Question", "Answer", "Note", "Timezone Offset"],
        [
          "2026-07-19T23:00:00+02:00",
          "2026-07-20T22:45:00+02:00",
          "Meditiert?",
          "true",
          "",
          "+02:00"
        ]
      ])

    assert {:ok, open_result} =
             JournalImport.import_file(first, filename: "journal-open.csv")

    assert open_result.cycles_inserted == 1
    assert Repo.one(from(c in "whoop_journal_cycles", select: c.cycle_end_at)) == nil

    assert {:ok, closed_result} = JournalImport.import_file(second)
    assert closed_result.cycles_updated == 1
    assert closed_result.questions_unchanged == 1
    assert Repo.aggregate("whoop_journal_cycles", :count, :id) == 1

    assert Repo.one(from(c in "whoop_journal_cycles", select: c.cycle_end_at)) ==
             "2026-07-20T20:45:00Z"

    assert Repo.one(
             from(f in "whoop_journal_import_files",
               where: f.sha256 == ^open_result.file_sha256,
               select: f.filename
             )
           ) == "journal-open.csv"
  end

  test "detects repeated files by SHA without rereading rows", %{dir: dir} do
    path =
      write_csv(dir, "repeat.csv", [
        ["Cycle Start", "Cycle End", "Question", "Answer", "Note", "Timezone Offset"],
        [
          "2026-07-18T22:30:00+02:00",
          "2026-07-19T07:15:00+02:00",
          "Meditiert?",
          "false",
          "",
          "+02:00"
        ]
      ])

    assert {:ok, first} = JournalImport.import_file(path)
    assert first.repeated_file == 0
    assert {:ok, second} = JournalImport.import_file(path)
    assert second.repeated_file == 1
    assert second.rows_read == 0
    assert second.previous_import["rows_read"] == 1
  end

  test "concurrent callers import one copy of the same file", %{dir: dir} do
    path =
      write_csv(dir, "concurrent.csv", [
        ["Cycle Start", "Cycle End", "Question", "Answer", "Note", "Timezone Offset"],
        [
          "2026-07-18T22:30:00+02:00",
          "2026-07-19T22:15:00+02:00",
          "Meditiert?",
          "true",
          "",
          "+02:00"
        ]
      ])

    results =
      1..2
      |> Task.async_stream(
        fn _ -> JournalImport.import_file(path) end,
        max_concurrency: 2,
        ordered: false,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, {:ok, result}} -> result.repeated_file end)
      |> Enum.sort()

    assert results == [0, 1]
    assert Repo.aggregate("whoop_journal_import_files", :count, :sha256) == 1
    assert Repo.aggregate("whoop_journal_cycles", :count, :id) == 1
    assert Repo.aggregate("whoop_journal_responses", :count, :id) == 1
  end

  test "updates overlapping rows without deleting omitted questions", %{dir: dir} do
    first =
      write_csv(dir, "first.csv", [
        ["Cycle Start", "Cycle End", "Question", "Answer", "Note", "Timezone Offset"],
        [
          "2026-07-18T22:30:00+02:00",
          "2026-07-19T07:15:00+02:00",
          "Koffein konsumiert?",
          "true",
          "old",
          "+02:00"
        ],
        [
          "2026-07-18T22:30:00+02:00",
          "2026-07-19T07:15:00+02:00",
          "Meditiert?",
          "false",
          "old",
          "+02:00"
        ]
      ])

    second =
      write_csv(dir, "second.csv", [
        ["Cycle Start", "Cycle End", "Question", "Answer", "Note", "Timezone Offset"],
        [
          "2026-07-18T22:30:00+02:00",
          "2026-07-19T07:15:00+02:00",
          "Koffein konsumiert?",
          "false",
          "new",
          "+02:00"
        ]
      ])

    assert {:ok, _} = JournalImport.import_file(first)
    assert {:ok, result} = JournalImport.import_file(second)
    assert result.cycles_updated == 1
    assert result.questions_updated == 1

    assert Repo.one(from(c in "whoop_journal_cycles", select: c.note)) == "new"
    assert Repo.aggregate("whoop_journal_responses", :count, :id) == 2

    assert Repo.one(
             from(r in "whoop_journal_responses",
               where: r.behavior_key == "caffeine_consumed",
               select: r.answer
             )
           ) == 0

    assert Repo.one(
             from(r in "whoop_journal_responses",
               where: r.behavior_key == "meditation",
               select: r.answer
             )
           ) == 0
  end

  test "counts invalid rows and safely skips same-file conflicts", %{dir: dir} do
    path =
      write_csv(dir, "conflict.csv", [
        ["Cycle Start", "Cycle End", "Question", "Answer", "Note", "Timezone Offset"],
        [
          "2026-07-18T22:30:00+02:00",
          "2026-07-19T07:15:00+02:00",
          "Meditiert?",
          "true",
          "same",
          "+02:00"
        ],
        [
          "2026-07-18T22:30:00+02:00",
          "2026-07-19T07:15:00+02:00",
          "Meditiert?",
          "false",
          "same",
          "+02:00"
        ],
        [
          "2026-07-18T22:30:00+02:00",
          "2026-07-19T07:15:00+02:00",
          "Koffein konsumiert?",
          "",
          "same",
          "+02:00"
        ],
        [
          "2026-07-18T22:30:00+02:00",
          "2026-07-19T07:15:00+02:00",
          "Genug Wasser getrunken?",
          "true",
          "other",
          "+02:00"
        ]
      ])

    assert {:ok, result} = JournalImport.import_file(path)
    assert result.rows_read == 4
    assert result.rows_valid == 1
    assert result.rows_invalid == 1
    assert result.rows_conflicts == 2

    assert Repo.aggregate("whoop_journal_responses", :count, :id) == 1
  end

  test "RFC4180 parser handles BOM, CRLF, escaped quotes, commas, and newlines", %{dir: dir} do
    path = Path.join(dir, "rfc.csv")

    File.write!(
      path,
      <<0xEF, 0xBB, 0xBF>> <>
        "Cycle Start,Cycle End,Question,Answer,Note,Timezone Offset\r\n" <>
        "\"2026-07-18T22:30:00+02:00\",\"2026-07-19T07:15:00+02:00\",\"Kurz vor dem Schlafengehen noch etwas gegessen?\",\"yes\",\"line 1\r\nline \"\"2\"\", still note\",\"+02:00\"\r\n"
    )

    assert {:ok, result} = JournalImport.import_file(path)
    assert result.rows_valid == 1

    assert Repo.one(from(c in "whoop_journal_cycles", select: c.note)) ==
             "line 1\r\nline \"2\", still note"
  end

  test "rejects unrelated WHOOP CSV shapes", %{dir: dir} do
    path =
      write_csv(dir, "workouts.csv", [
        ["Workout start", "Workout end", "Sport", "Strain"],
        ["2026-07-19T10:00:00Z", "2026-07-19T11:00:00Z", "running", "8.2"]
      ])

    assert {:error, {:unsupported_shape, _}} = JournalImport.import_file(path)
  end

  test "does not ledger a six-column file when every data row is invalid", %{dir: dir} do
    path =
      write_csv(dir, "invalid-journal.csv", [
        [
          "Startzeit des Zyklus",
          "Endzeit des Zyklus",
          "Zeitzone des Zyklus",
          "Fragetext",
          "Beantwortet mit Ja",
          "Anmerkungen"
        ],
        ["not a time", "", "UTC+02:00", "Meditiert?", "maybe", ""]
      ])

    assert {:error, :no_valid_journal_rows} = JournalImport.import_file(path)
    assert Repo.aggregate("whoop_journal_import_files", :count, :sha256) == 0
  end

  defp write_csv(dir, filename, rows) do
    path = Path.join(dir, filename)
    File.write!(path, Enum.map_join(rows, "\n", &csv_line/1))
    path
  end

  defp csv_line(row), do: Enum.map_join(row, ",", &csv_field/1)

  defp csv_field(value) do
    value = to_string(value)

    if String.contains?(value, [",", "\"", "\n", "\r"]) do
      "\"" <> String.replace(value, "\"", "\"\"") <> "\""
    else
      value
    end
  end
end
