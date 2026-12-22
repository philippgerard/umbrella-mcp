defmodule Mcp.FoodResidualTest do
  @moduledoc """
  Residual branch coverage for the food slice (image / pipeline / lookup / edit /
  food capture). Stub-driven via the `:off_request`, `:usda_request`, `:llm_request`
  seams; image I/O writes to a per-run temp store (`:image_store_path`). Targets the
  branches the existing food tests leave uncovered.
  """
  use ExUnit.Case, async: false

  alias Mcp.Food
  alias Mcp.Food.{Edit, Lookup, Pipeline, Entry}
  alias Mcp.Food.Image, as: Img
  alias Mcp.Repos.Food, as: Repo

  setup do
    food = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Food, shared: true)
    llm = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Llm, shared: true)

    store = Path.join(System.tmp_dir!(), "food-residual-#{System.unique_integer([:positive])}")
    File.mkdir_p!(store)
    Application.put_env(:mcp, :image_store_path, store)

    # Every logged meal now enqueues background analysis, and this file does not
    # own the Oban sandbox — stub the enqueue seam so a real Oban.insert/1 does
    # not fail the reservation and mark entries "failed".
    Application.put_env(:mcp, :food_analysis_enqueue, fn _entry_id -> :ok end)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(food)
      Ecto.Adapters.SQL.Sandbox.stop_owner(llm)
      File.rm_rf(store)

      for k <- [
            :off_request,
            :usda_request,
            :usda_api_key,
            :llm_request,
            :image_store_path,
            :food_analysis_enqueue,
            :portion_safety_factor
          ],
          do: Application.delete_env(:mcp, k)
    end)

    {:ok, store: store}
  end

  # ── seam stubs ──────────────────────────────────────────────────────────────

  defp stub_off(fun), do: Application.put_env(:mcp, :off_request, fun)

  defp stub_usda(fun) do
    Application.put_env(:mcp, :usda_api_key, "test-key")
    Application.put_env(:mcp, :usda_request, fun)
  end

  defp stub_llm(fun), do: Application.put_env(:mcp, :llm_request, fun)

  defp http_ok(body) when is_map(body), do: {:ok, 200, Jason.encode!(body)}

  defp model_json(json), do: {:ok, %{text: Jason.encode!(json), usage: %{}, model: "stub/model"}}

  defp item_payload(over) do
    Map.merge(
      %{
        "label" => "Cooked rice",
        "identity_kind" => "generic",
        "identity_confidence" => "high",
        "portion_g" => 200,
        "portion_desc" => "1 cup",
        "portion_confidence" => "high",
        "suggested_search_terms" => ["rice"],
        "barcode_hint" => nil,
        "nutrition_label" => nil,
        "dish_role" => "main",
        "cuisine" => "other"
      },
      over
    )
  end

  defp ciqual_rice! do
    Repo.query!(
      "INSERT INTO ciqual_foods (alim_code, food_label, food_group, kcal_per_100g, protein_per_100g, carbs_per_100g, fat_per_100g, ingested_at) VALUES (?,?,?,?,?,?,?,0)",
      [9104, "Rice, white, cooked", "cereal products", 130.0, 2.7, 28.0, 0.3]
    )
  end

  defp ciqual_row!(code, label, kcal) do
    Repo.query!(
      "INSERT INTO ciqual_foods (alim_code, food_label, food_group, kcal_per_100g, protein_per_100g, carbs_per_100g, fat_per_100g, ingested_at) VALUES (?,?,?,?,?,?,?,0)",
      [code, label, "other", kcal, 1.0, 1.0, 1.0]
    )
  end

  defp off_product(body), do: http_ok(%{"status" => 1, "product" => body})

  defp off_search(products), do: http_ok(%{"products" => products})

  defp usda_food(over) do
    Map.merge(
      %{
        "fdcId" => 999,
        "description" => "Ramen",
        "dataType" => "SR Legacy",
        "foodNutrients" => [
          %{"nutrientId" => 1008, "value" => 130},
          %{"nutrientId" => 1003, "value" => 2.7},
          %{"nutrientId" => 1005, "value" => 28},
          %{"nutrientId" => 1004, "value" => 0.3}
        ]
      },
      over
    )
  end

  defp noisy_jpeg(side \\ 120) do
    raw = :crypto.strong_rand_bytes(side * side * 3)
    {:ok, vimg} = Vix.Vips.Image.new_from_binary(raw, side, side, 3, :VIPS_FORMAT_UCHAR)
    {:ok, jpg} = Image.write(vimg, :memory, suffix: ".jpg", quality: 90)
    jpg
  end

  defp entry!(attrs) do
    Repo.insert!(
      struct(
        %Entry{
          logged_at: 0,
          eaten_at: 0,
          local_date: "2026-06-23",
          input_modality: "text",
          status: "unanalyzed"
        },
        attrs
      )
    )
  end

  defp add_item(entry_id, overrides \\ %{}) do
    base = %{
      "food_label" => "Oatmeal",
      "identity_source" => "llm",
      "identity_confidence" => "high",
      "identity_kind" => "generic",
      "portion_source" => "llm",
      "portion_confidence" => "high",
      "portion_g" => 200,
      "portion_desc" => "1 bowl",
      "nutrition_source" => "usda",
      "nutrition_source_ref" => "usda:1",
      "nutrition_data_type" => "SR Legacy",
      "nutrition_match_score" => 0.9,
      "nutrition_confidence" => "high",
      "nutrients_per_100g" => %{
        "kcal_per_100g" => 68,
        "protein_per_100g" => 2.4,
        "carbs_per_100g" => 12,
        "fat_per_100g" => 1.4
      },
      "dish_role" => "main",
      "cuisine" => "other"
    }

    Food.persist_pipeline_items(entry_id, [Map.merge(base, overrides)])
    Food.recalc_entry_totals(entry_id)
    one("SELECT id FROM food_items WHERE entry_id = ? ORDER BY id DESC LIMIT 1", [entry_id])
  end

  defp one(sql, params) do
    %{rows: [[v | _] | _]} = Repo.query!(sql, params)
    v
  end

  # ── image.ex ────────────────────────────────────────────────────────────────

  describe "image.ex store paths + mime" do
    test "ext_for_mime maps known mimes and degrades unknown/nil to bin" do
      assert Img.ext_for_mime("image/png") == "png"
      assert Img.ext_for_mime("IMAGE/JPEG") == "jpg"
      assert Img.ext_for_mime("application/zip") == "bin"
      assert Img.ext_for_mime(nil) == "bin"
    end

    test "store_path + local_path resolve under the configured store", %{store: store} do
      assert Img.store_path() == store
      assert Img.local_path("2026-06/x.jpg") == Path.join(store, "2026-06/x.jpg")
    end

    test "save_image writes <store>/YYYY-MM/<sha>.<ext> and delete removes it", %{store: store} do
      {:ok, norm} = Img.normalize(noisy_jpeg(), "image/jpeg")
      saved = Img.save_image(norm.bytes, norm.mime)

      assert saved.sha256 == :crypto.hash(:sha256, norm.bytes) |> Base.encode16(case: :lower)
      assert saved.rel_path =~ ~r"^\d{4}-\d{2}/[0-9a-f]{64}\.jpg$"
      assert saved.local_path == Path.join(store, saved.rel_path)
      assert File.exists?(saved.local_path)
      assert saved.bytes == byte_size(norm.bytes)

      assert Img.delete_image_file(saved.rel_path) == true
      refute File.exists?(saved.local_path)
      # a second delete fails (already gone), and traversal / absolute / non-binary are refused
      assert Img.delete_image_file(saved.rel_path) == false
      assert Img.delete_image_file("../escape.jpg") == false
      assert Img.delete_image_file("/etc/passwd") == false
      assert Img.delete_image_file(:not_a_path) == false
    end

    test "normalize fails closed when libvips can't decode valid-magic junk" do
      junk = <<0xFF, 0xD8, 0xFF>> <> :crypto.strong_rand_bytes(8000)
      assert {:error, %{reason: :decode_failed}} = Img.normalize(junk, "image/jpeg")
    end

    test "downscale_for_vision passes an already-small image through untouched" do
      small = noisy_jpeg(120)
      assert Img.downscale_for_vision(small) == small
    end
  end

  # ── pipeline.ex run/1 residual ──────────────────────────────────────────────

  describe "pipeline.ex run/1 error + status branches" do
    test "an identifier error degrades to unanalyzed" do
      stub_llm(fn _m, _model, _msgs, _opts -> {:error, "upstream 500"} end)
      res = Pipeline.run(%{description: "x"})
      assert res["status"] == "unanalyzed"
      assert res["status_reason"] =~ "identify_failed"
      assert res["items"] == []
    end

    test "an empty item list is a failed run" do
      stub_llm(fn _m, _model, _msgs, _opts -> model_json(%{"items" => []}) end)
      res = Pipeline.run(%{description: "x"})
      assert res["status"] == "failed"
      assert res["status_reason"] =~ "no items"
    end

    test "all items failing to resolve is a failed run" do
      stub_llm(fn _m, _model, _msgs, opts ->
        case opts[:task] do
          "identify" ->
            model_json(%{
              "items" => [item_payload(%{"label" => "Mystery", "identity_kind" => "homemade"})]
            })

          "macros" ->
            {:error, "macros down"}

          "verify" ->
            model_json(%{
              "verdicts" => [
                %{
                  "consistent" => true,
                  "reason" => "same cooked food",
                  "corrected_per_100g" => nil
                }
              ]
            })
        end
      end)

      res = Pipeline.run(%{description: "mystery"})
      assert res["status"] == "failed"
      assert res["status_reason"] =~ "no items resolved"
    end

    test "a mix of resolved + unresolved items is partial" do
      ciqual_rice!()

      stub_llm(fn _m, _model, _msgs, opts ->
        case opts[:task] do
          "identify" ->
            model_json(%{
              "items" => [
                item_payload(%{"label" => "Cooked rice", "cuisine" => "italian"}),
                item_payload(%{"label" => "Grandma stew", "identity_kind" => "homemade"})
              ]
            })

          "macros" ->
            {:error, "macros down"}

          "verify" ->
            model_json(%{
              "verdicts" => [
                %{
                  "consistent" => true,
                  "reason" => "same cooked food",
                  "corrected_per_100g" => nil
                }
              ]
            })
        end
      end)

      res = Pipeline.run(%{description: "rice and stew"})
      assert res["status"] == "partial"
      assert res["status_reason"] =~ "partial:"
      assert [%{"nutrition_source" => "ciqual"}] = res["items"]
    end

    test "a low portion confidence flags needs_review" do
      ciqual_rice!()

      stub_llm(fn _m, _model, _msgs, _opts ->
        model_json(%{
          "items" => [
            item_payload(%{"cuisine" => "italian", "portion_confidence" => "low"})
          ]
        })
      end)

      res = Pipeline.run(%{description: "a cup of rice"})
      assert res["status"] == "needs_review"
    end

    test "a consistent verifier verdict leaves the DB match in place and persists the verdict" do
      e = entry!(%{})

      stub_off(fn _u, _h ->
        off_search([
          %{
            "code" => "778",
            "product_name" => "Protein Bar",
            "brands" => "Acme",
            "nutriments" => %{
              "energy-kcal_100g" => 350,
              "proteins_100g" => 20,
              "carbohydrates_100g" => 40,
              "fat_100g" => 12
            }
          }
        ])
      end)

      stub_llm(fn _m, _model, _msgs, opts ->
        case opts[:task] do
          "identify" ->
            model_json(%{
              "items" => [
                item_payload(%{"label" => "Protein bar", "identity_kind" => "branded"})
              ]
            })

          "verify" ->
            model_json(%{"verdicts" => [%{"consistent" => true, "reason" => "matches"}]})
        end
      end)

      res = Pipeline.run(%{description: "a protein bar", entry_id: e.id})
      assert res["status"] == "needs_review"
      assert [item] = res["items"]
      assert item["nutrition_source"] == "off"
      assert item["nutrition_confidence"] == "low"

      assert %{rows: [[1]]} =
               Repo.query!(
                 "SELECT COUNT(*) FROM verify_verdicts WHERE entry_id = ? AND consistent = 1",
                 [e.id]
               )
    end

    test "a verifier provider failure retains the fuzzy candidate as review-required" do
      e = entry!(%{})
      ciqual_rice!()

      stub_llm(fn _m, _model, _msgs, opts ->
        case opts[:task] do
          "identify" ->
            model_json(%{
              "items" => [item_payload(%{"label" => "Cooked rice", "cuisine" => "italian"})]
            })

          "verify" ->
            {:error, "verifier unavailable"}
        end
      end)

      res = Pipeline.run(%{description: "cooked rice", entry_id: e.id})
      assert res["status"] == "needs_review"
      assert [%{"nutrition_source" => "ciqual", "nutrition_confidence" => "low"}] = res["items"]
      assert %{rows: [[0]]} = Repo.query!("SELECT COUNT(*) FROM verify_verdicts", [])
    end

    test "a short verifier batch does not manufacture or persist consistency for its tail" do
      e = entry!(%{})
      ciqual_rice!()

      stub_llm(fn _m, _model, _msgs, opts ->
        case opts[:task] do
          "identify" ->
            model_json(%{
              "items" => [
                item_payload(%{"label" => "Cooked rice", "cuisine" => "italian"}),
                item_payload(%{"label" => "Rice", "cuisine" => "italian"})
              ]
            })

          "verify" ->
            model_json(%{
              "verdicts" => [
                %{
                  "consistent" => true,
                  "reason" => "same cooked rice",
                  "corrected_per_100g" => nil
                }
              ]
            })
        end
      end)

      res = Pipeline.run(%{description: "rice and spaghetti", entry_id: e.id})
      assert res["status"] == "needs_review"
      assert [rice, second_rice] = res["items"]
      assert rice["nutrition_confidence"] == "low"
      assert second_rice["nutrition_confidence"] == "low"

      assert %{rows: [[1]]} =
               Repo.query!("SELECT COUNT(*) FROM verify_verdicts WHERE entry_id = ?", [e.id])

      assert %{rows: [["Cooked rice"]]} =
               Repo.query!("SELECT item_label FROM verify_verdicts WHERE entry_id = ?", [e.id])
    end

    test "a correction without a stored entry is applied but not persisted" do
      stub_off(fn _u, _h ->
        off_search([
          %{
            "code" => "778",
            "product_name" => "Protein Bar",
            "brands" => "Acme",
            "nutriments" => %{
              "energy-kcal_100g" => 350,
              "proteins_100g" => 20,
              "carbohydrates_100g" => 40,
              "fat_100g" => 12
            }
          }
        ])
      end)

      stub_llm(fn _m, _model, _msgs, opts ->
        case opts[:task] do
          "identify" ->
            model_json(%{
              "items" => [
                item_payload(%{"label" => "Protein bar", "identity_kind" => "branded"})
              ]
            })

          "verify" ->
            model_json(%{
              "verdicts" => [
                %{
                  "consistent" => false,
                  "reason" => "wrong form",
                  "corrected_per_100g" => %{
                    "kcal_per_100g" => 300,
                    "protein_per_100g" => 18,
                    "carbs_per_100g" => 30,
                    "fat_per_100g" => 10,
                    "sugar_per_100g" => 5,
                    "fiber_per_100g" => 1,
                    "sodium_per_100g" => 1,
                    "water_per_100g" => nil,
                    "caffeine_per_100g" => 0,
                    "alcohol_per_100g" => 0
                  }
                }
              ]
            })
        end
      end)

      res = Pipeline.run(%{description: "a protein bar"})
      assert res["status"] == "needs_review"
      assert [item] = res["items"]
      assert item["nutrition_confidence"] == "low"
      assert String.starts_with?(item["nutrition_source_ref"], "llm-corrected-from:off:")
      assert %{rows: [[0]]} = Repo.query!("SELECT COUNT(*) FROM verify_verdicts", [])
    end
  end

  describe "pipeline.ex barcode_pipeline" do
    test "an OFF hit resolves to a single analyzed item" do
      stub_off(fn url, _h ->
        assert url =~ "/product/"

        off_product(%{
          "code" => "5012345",
          "product_name" => "Cola",
          "brands" => "Acme",
          "nutriments" => %{
            "energy-kcal_100g" => 42,
            "proteins_100g" => 0,
            "carbohydrates_100g" => 11,
            "fat_100g" => 0
          }
        })
      end)

      res = Pipeline.barcode_pipeline("5012345", 330, "1 can")
      assert res["status"] == "analyzed"
      assert [%{"nutrition_source" => "off", "portion_g" => 330}] = res["items"]
    end

    test "an out-of-bounds barcode portion or provider vector requires review" do
      stub_off(fn _u, _h ->
        off_product(%{
          "code" => "5012345",
          "product_name" => "Malformed cola",
          "brands" => "Acme",
          "nutriments" => %{
            "energy-kcal_100g" => 1.0e308,
            "proteins_100g" => 0,
            "carbohydrates_100g" => 0,
            "fat_100g" => 0,
            "alcohol_100g" => 0
          }
        })
      end)

      res = Pipeline.barcode_pipeline("5012345", -10, "invalid")

      assert res["status"] == "needs_review"
      assert res["status_reason"] == "barcode data fell outside supported numeric bounds"
      assert [item] = res["items"]
      assert item["portion_g"] == nil
      assert item["nutrition_confidence"] == "low"
      assert item["nutrients_per_100g"]["kcal_per_100g"] == nil
      assert item["nutrients_per_100g"]["alcohol_per_100g"] == 0
    end

    test "known alcohol energy rejects an impossible incomplete barcode vector" do
      stub_off(fn _u, _h ->
        off_product(%{
          "code" => "5012345",
          "product_name" => "Incomplete spirit",
          "brands" => "Acme",
          "nutriments" => %{
            "energy-kcal_100g" => 60,
            "alcohol_100g" => 32.9
          }
        })
      end)

      res = Pipeline.barcode_pipeline("5012345", 100, "100g")

      assert res["status"] == "needs_review"
      assert [item] = res["items"]
      assert item["nutrition_confidence"] == "low"
      assert item["nutrients_per_100g"]["alcohol_per_100g"] == 32.9
    end

    test "an OFF miss falls back to USDA branded" do
      stub_off(fn _u, _h -> http_ok(%{"status" => 0}) end)

      stub_usda(fn _u, _h ->
        http_ok(%{
          "foods" => [
            usda_food(%{"fdcId" => 7, "description" => "Branded bar", "dataType" => "Branded"})
          ]
        })
      end)

      res = Pipeline.barcode_pipeline("000111")
      assert res["status"] == "analyzed"
      assert [%{"nutrition_source" => "usda"}] = res["items"]
    end

    test "a barcode absent from both OFF and USDA fails" do
      stub_off(fn _u, _h -> http_ok(%{"status" => 0}) end)
      stub_usda(fn _u, _h -> http_ok(%{"foods" => []}) end)

      res = Pipeline.barcode_pipeline("404404")
      assert res["status"] == "failed"
      assert res["status_reason"] =~ "not found"
      assert res["items"] == []
    end
  end

  # ── lookup.ex resolve_item residual ─────────────────────────────────────────

  describe "lookup.ex resolve_item residual" do
    test "an uncertain portion gets a conservative-high safety margin baked into the desc" do
      ciqual_rice!()
      Application.put_env(:mcp, :portion_safety_factor, 1.2)

      assert {:ok, item} =
               Lookup.resolve_item(
                 item_payload(%{"cuisine" => "italian", "portion_confidence" => "medium"})
               )

      assert item["portion_g"] == 240
      assert item["portion_desc"] =~ "est. margin"
    end

    test "a barcode_hint drives an authoritative OFF probe whose label wins" do
      stub_off(fn url, _h ->
        assert url =~ "/product/"

        off_product(%{
          "code" => "5012345",
          "product_name" => "Acme Cola",
          "brands" => "Acme",
          "nutriments" => %{
            "energy-kcal_100g" => 42,
            "proteins_100g" => 0,
            "carbohydrates_100g" => 11,
            "fat_100g" => 0
          }
        })
      end)

      assert {:ok, item} =
               Lookup.resolve_item(
                 item_payload(%{"label" => "a fizzy drink", "barcode_hint" => "5012345"})
               )

      assert item["nutrition_source"] == "off"
      assert item["nutrition_source_ref"] == "off:5012345"
      # authoritative barcode hit overrides the identifier label
      assert item["food_label"] == "Acme Cola"
    end

    test "the raw-vs-branded form gate rejects a Branded row and falls back to LLM macros" do
      # generic + european → ciqual (miss) then usda (Branded → form-gated) then off (miss) → llm
      stub_usda(fn _u, _h ->
        http_ok(%{
          "foods" => [usda_food(%{"description" => "Beef stew", "dataType" => "Branded"})]
        })
      end)

      stub_off(fn _u, _h -> off_search([]) end)

      stub_llm(fn _m, _model, _msgs, opts ->
        assert opts[:task] == "macros"

        model_json(%{
          "kcal_per_100g" => 120,
          "protein_per_100g" => 9,
          "carbs_per_100g" => 8,
          "fat_per_100g" => 5
        })
      end)

      assert {:ok, item} =
               Lookup.resolve_item(
                 item_payload(%{"label" => "Beef stew", "cuisine" => "italian"})
               )

      assert item["nutrition_source"] == "llm"
    end

    test "a non-european cuisine probes USDA first; an incoherent kcal lands low confidence" do
      stub_usda(fn _u, _h ->
        http_ok(%{
          "foods" => [
            usda_food(%{
              "description" => "Ramen",
              "dataType" => "SR Legacy",
              "foodNutrients" => [
                %{"nutrientId" => 1008, "value" => 300},
                %{"nutrientId" => 1003, "value" => 10},
                %{"nutrientId" => 1005, "value" => 10},
                %{"nutrientId" => 1004, "value" => 10},
                %{"nutrientId" => 1079, "value" => 0},
                %{"nutrientId" => 1018, "value" => 0}
              ]
            })
          ]
        })
      end)

      stub_off(fn _u, _h -> raise "off must not be reached first" end)

      assert {:ok, item} =
               Lookup.resolve_item(item_payload(%{"label" => "Ramen", "cuisine" => "japanese"}))

      assert item["nutrition_source"] == "usda"
      assert item["nutrition_confidence"] == "low"
    end

    test "OFF search alternatives are shaped with a brand suffix" do
      stub_off(fn _u, _h ->
        off_search([
          %{
            "code" => "1",
            "product_name" => "Protein Bar",
            "brands" => "Acme",
            "nutriments" => %{
              "energy-kcal_100g" => 350,
              "proteins_100g" => 20,
              "carbohydrates_100g" => 40,
              "fat_100g" => 12
            }
          },
          %{
            "code" => "2",
            "product_name" => "Protein Bar Deluxe",
            "brands" => "Zeta",
            "nutriments" => %{
              "energy-kcal_100g" => 360,
              "proteins_100g" => 22,
              "carbohydrates_100g" => 38,
              "fat_100g" => 13
            }
          }
        ])
      end)

      assert {:ok, item} =
               Lookup.resolve_item(
                 item_payload(%{"label" => "Protein bar", "identity_kind" => "branded"})
               )

      assert [alt | _] = item["alternatives"]
      assert alt["food_label"] =~ "(Zeta)"
    end

    test "a DB match patches in caffeine from the caffeine table" do
      ciqual_row!(99_001, "Espresso", 2.0)

      assert {:ok, item} =
               Lookup.resolve_item(item_payload(%{"label" => "Espresso", "cuisine" => "italian"}))

      assert item["nutrition_source"] == "ciqual"
      assert is_number(item["nutrients_per_100g"]["caffeine_per_100g"])
    end
  end

  # ── edit.ex residual ────────────────────────────────────────────────────────

  describe "edit.ex reanalyze + not-found branches" do
    test "reanalyze (text) fails closed when a manual item cannot be reconciled" do
      ciqual_rice!()
      e = entry!(%{input_modality: "text", raw_input: "cooked rice"})
      manual = add_item(e.id, %{"food_label" => "Side salad", "nutrition_source" => "manual"})
      _fuzzy = add_item(e.id, %{"food_label" => "Old guess"})

      stub_llm(fn _m, _model, _msgs, opts ->
        case opts[:task] do
          "identify" ->
            model_json(%{"items" => [item_payload(%{"cuisine" => "italian"})]})

          "verify" ->
            model_json(%{
              "verdicts" => [
                %{
                  "consistent" => true,
                  "reason" => "same cooked food",
                  "corrected_per_100g" => nil
                }
              ]
            })
        end
      end)

      before =
        Repo.query!("SELECT id, food_label FROM food_items WHERE entry_id = ? ORDER BY id", [e.id]).rows

      assert {:error, message} = Edit.reanalyze_entry(e.id)
      assert message =~ "could not safely reconcile manual items"

      assert Repo.query!(
               "SELECT id, food_label FROM food_items WHERE entry_id = ? ORDER BY id",
               [e.id]
             ).rows == before

      assert one("SELECT COUNT(*) FROM item_revisions WHERE item_id = ?", [manual]) == 0
    end

    test "reanalyze with force deletes manual items too" do
      ciqual_rice!()
      e = entry!(%{input_modality: "text", raw_input: "cooked rice"})
      add_item(e.id, %{"food_label" => "Side salad", "nutrition_source" => "manual"})

      stub_llm(fn _m, _model, _msgs, _opts ->
        model_json(%{"items" => [item_payload(%{"cuisine" => "italian"})]})
      end)

      assert {:ok, entry} = Edit.reanalyze_entry(e.id, true)
      assert Enum.map(entry["items"], & &1["food_label"]) == ["Cooked rice"]
    end

    test "reanalyze (barcode) re-runs the barcode pipeline" do
      e = entry!(%{input_modality: "barcode", raw_input: "5012345"})

      stub_off(fn _u, _h ->
        off_product(%{
          "code" => "5012345",
          "product_name" => "Cola",
          "brands" => "Acme",
          "nutriments" => %{
            "energy-kcal_100g" => 42,
            "proteins_100g" => 0,
            "carbohydrates_100g" => 11,
            "fat_100g" => 0
          }
        })
      end)

      assert {:ok, entry} = Edit.reanalyze_entry(e.id)
      assert [%{"nutrition_source" => "off"}] = entry["items"]
      assert entry["status"] == "analyzed"
    end

    test "barcode reanalysis refreshes nutrition without losing the owner-stated portion" do
      barcode = "5012345"

      stub_off(fn _u, _h ->
        off_product(%{
          "code" => barcode,
          "product_name" => "Cola",
          "brands" => "Acme",
          "nutriments" => %{
            "energy-kcal_100g" => 42,
            "proteins_100g" => 0,
            "carbohydrates_100g" => 11,
            "fat_100g" => 0
          }
        })
      end)

      assert {:ok, logged} =
               Food.log_barcode(%{
                 "barcode" => barcode,
                 "grams_consumed" => 330,
                 "portion_desc" => "1 bottle"
               })

      entry_id = logged["entry"]["id"]

      for {force, kcal_per_100g} <- [{false, 50}, {true, 60}] do
        Repo.query!("DELETE FROM food_lookup_cache")

        stub_off(fn _u, _h ->
          off_product(%{
            "code" => barcode,
            "product_name" => "Cola refreshed",
            "brands" => "Acme",
            "nutriments" => %{
              "energy-kcal_100g" => kcal_per_100g,
              "proteins_100g" => 0,
              "carbohydrates_100g" => 11,
              "fat_100g" => 0
            }
          })
        end)

        assert {:ok, refreshed} = Edit.reanalyze_entry(entry_id, force)
        assert refreshed["status"] == "analyzed"
        assert refreshed["kcal"] == kcal_per_100g * 3.3

        assert [item] = refreshed["items"]
        assert item["food_label"] == "Cola refreshed"
        assert item["portion_g"] == 330.0
        assert item["portion_desc"] == "1 bottle"
        assert item["kcal"] == kcal_per_100g * 3.3
      end
    end

    test "reanalyze (image) reads the stored photo and re-runs the vision pipeline", %{
      store: store
    } do
      ciqual_rice!()
      norm = noisy_jpeg() |> Img.normalize("image/jpeg") |> elem(1)
      saved = Img.save_image(norm.bytes, norm.mime)
      assert File.exists?(Path.join(store, saved.rel_path))

      e =
        entry!(%{
          input_modality: "image",
          image_storage: "local",
          image_local_path: saved.rel_path
        })

      stub_llm(fn _m, _model, msgs, opts ->
        case opts[:task] do
          "identify" ->
            assert Enum.any?(msgs, fn m -> is_list(m.content) end)
            model_json(%{"items" => [item_payload(%{"cuisine" => "italian"})]})

          "verify" ->
            model_json(%{
              "verdicts" => [
                %{
                  "consistent" => true,
                  "reason" => "same cooked food",
                  "corrected_per_100g" => nil
                }
              ]
            })
        end
      end)

      assert {:ok, entry} = Edit.reanalyze_entry(e.id)
      assert [%{"nutrition_source" => "ciqual"}] = entry["items"]
    end

    test "mutation tools error on a missing item" do
      assert {:error, msg1} = Edit.update_item(%{"id" => 999_999, "kcal" => 1})
      assert msg1 =~ "not found"
      assert {:error, msg2} = Edit.confirm_item(999_999)
      assert msg2 =~ "not found"
      assert {:error, msg3} = Edit.delete_item(999_999)
      assert msg3 =~ "not found"
    end

    test "delete_entry cleans up the stored image file", %{store: store} do
      norm = noisy_jpeg() |> Img.normalize("image/jpeg") |> elem(1)
      saved = Img.save_image(norm.bytes, norm.mime)
      e = entry!(%{image_storage: "local", image_local_path: saved.rel_path})
      add_item(e.id)

      assert {:ok, %{"deleted" => 1}} = Edit.delete_entry(e.id)
      refute File.exists?(Path.join(store, saved.rel_path))
    end
  end

  # ── food.ex capture residual ────────────────────────────────────────────────

  describe "food.ex capture (image / barcode / url)" do
    test "log_food (image_base64) normalizes, stores, and queues the vision pipeline" do
      ciqual_rice!()
      b64 = Base.encode64(noisy_jpeg())
      Application.put_env(:mcp, :food_analysis_enqueue, fn _entry_id -> :ok end)

      stub_llm(fn _m, _model, _msgs, _opts ->
        flunk("photo analysis must not run inside food_log_food")
      end)

      assert {:ok, res} = Food.log_food(%{"image_base64" => b64, "image_mime" => "image/jpeg"})
      assert res["entry"]["input_modality"] == "image"
      assert res["entry"]["has_image"] == true
      assert res["entry"]["analysis"]["state"] == "queued"
      assert res["items"] == []

      assert %{rows: [[1]]} =
               Repo.query!("SELECT COUNT(*) FROM food_entries WHERE image_storage = 'local'", [])
    end

    test "lookup_food (image_base64) previews via vision and stores nothing" do
      ciqual_rice!()
      b64 = Base.encode64(noisy_jpeg())

      stub_llm(fn _m, _model, _msgs, opts ->
        case opts[:task] do
          "identify" ->
            model_json(%{"items" => [item_payload(%{"cuisine" => "italian"})]})

          "verify" ->
            model_json(%{
              "verdicts" => [
                %{
                  "consistent" => true,
                  "reason" => "same cooked food",
                  "corrected_per_100g" => nil
                }
              ]
            })
        end
      end)

      assert {:ok, res} = Food.lookup_food(%{"image_base64" => b64, "image_mime" => "image/jpeg"})
      assert res["status"] == "needs_review"
      assert [it] = res["items"]
      assert Map.has_key?(it, "consumed")
      assert %{rows: [[0]]} = Repo.query!("SELECT COUNT(*) FROM food_entries", [])
    end

    test "log_barcode runs the barcode pipeline and persists the entry" do
      stub_off(fn _u, _h ->
        off_product(%{
          "code" => "5012345",
          "product_name" => "Cola",
          "brands" => "Acme",
          "nutriments" => %{
            "energy-kcal_100g" => 42,
            "proteins_100g" => 0,
            "carbohydrates_100g" => 11,
            "fat_100g" => 0
          }
        })
      end)

      assert {:ok, res} =
               Food.log_barcode(%{"barcode" => "5012345", "grams_consumed" => 330})

      assert res["entry"]["input_modality"] == "barcode"
      assert [%{"nutrition_source" => "off"}] = res["items"]
    end

    test "lookup_food rejects a private image_url through the SSRF guard" do
      assert {:error, msg} = Food.lookup_food(%{"image_url" => "http://169.254.169.254/x.jpg"})
      assert msg =~ "image_url:"
    end
  end

  # ── meal_type normalization (the Lethe plain-text crash) ────────────────────

  describe "meal_type normalization" do
    test "normalize_meal_type keeps canonical values, maps synonyms, nils the rest" do
      assert Food.normalize_meal_type("lunch") == "lunch"
      # case + surrounding whitespace are tolerated
      assert Food.normalize_meal_type("  Dinner ") == "dinner"
      # synonyms fold into the allowed set
      assert Food.normalize_meal_type("brunch") == "breakfast"
      assert Food.normalize_meal_type("supper") == "dinner"
      assert Food.normalize_meal_type("afternoon snack") == "snack"
      # anything off-list (blank, phrase, non-string) becomes nil, never a raw value
      assert Food.normalize_meal_type("") == nil
      assert Food.normalize_meal_type("second breakfast at the cafe") == nil
      assert Food.normalize_meal_type(nil) == nil
      assert Food.normalize_meal_type(42) == nil
    end

    test "log_food with an off-list meal_type logs cleanly instead of raising" do
      ciqual_rice!()

      stub_llm(fn _m, _model, _msgs, _opts ->
        model_json(%{"items" => [item_payload(%{"cuisine" => "italian"})]})
      end)

      # Pre-fix this raised Ecto.ConstraintError on the food_entries CHECK and
      # crashed the whole tool call; now the bad meal_type is coerced to nil.
      # meal_type is written when the row is reserved, so it is observable on
      # the receipt without waiting for analysis.
      assert {:ok, res} =
               Food.log_food(%{"description" => "a bowl of rice", "meal_type" => "elevenses"})

      assert res["accepted"] == true
      assert res["entry"]["meal_type"] == nil
      assert res["analysis"]["state"] == "queued"
    end

    test "log_food with a synonym meal_type stores the canonical value" do
      ciqual_rice!()

      stub_llm(fn _m, _model, _msgs, _opts ->
        model_json(%{"items" => [item_payload(%{"cuisine" => "italian"})]})
      end)

      assert {:ok, res} =
               Food.log_food(%{"description" => "a bowl of rice", "meal_type" => "brunch"})

      assert res["entry"]["meal_type"] == "breakfast"
    end
  end
end
