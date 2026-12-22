defmodule Mcp.FoodClientsTest do
  @moduledoc """
  Stub-driven coverage for the food external clients + LLM-driven paths. The
  OFF/USDA HTTP calls and the `Mcp.Llm` provider POST are routed through app-env
  seams (`:off_request`, `:usda_request`, `:llm_request`), so off/usda/identify/
  lookup/pipeline and the `Food.log_food`/`lookup_food` success paths run fully
  offline against canned responses.
  """
  use ExUnit.Case, async: false

  alias Mcp.Food
  alias Mcp.Food.{Off, Usda, Lookup, Identify, Pipeline, Entry, LogFoodWorker}
  alias Mcp.Repos.Food, as: Repo

  setup do
    food = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Food, shared: true)
    llm = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Llm, shared: true)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(food)
      Ecto.Adapters.SQL.Sandbox.stop_owner(llm)

      for k <- [
            :off_request,
            :usda_request,
            :usda_api_key,
            :llm_request,
            :food_analysis_enqueue,
            :portion_safety_factor
          ],
          do: Application.delete_env(:mcp, k)
    end)

    :ok
  end

  # ── seam stubs ──────────────────────────────────────────────────────────────

  defp stub_off(fun), do: Application.put_env(:mcp, :off_request, fun)

  defp stub_usda(fun) do
    Application.put_env(:mcp, :usda_api_key, "test-key")
    Application.put_env(:mcp, :usda_request, fun)
  end

  defp stub_llm(fun), do: Application.put_env(:mcp, :llm_request, fun)

  defp http_ok(body) when is_map(body), do: {:ok, 200, Jason.encode!(body)}

  # A canned provider result: `text` is the model's JSON output (what the gateway
  # hands back as `{:ok, %{text, usage, model}}`).
  defp model_json(json), do: {:ok, %{text: Jason.encode!(json), usage: %{}, model: "stub/model"}}

  defp ciqual_rice! do
    Repo.query!(
      "INSERT INTO ciqual_foods (alim_code, food_label, food_group, kcal_per_100g, protein_per_100g, carbs_per_100g, fat_per_100g, ingested_at) VALUES (?,?,?,?,?,?,?,0)",
      [9104, "Rice, white, cooked", "cereal products", 130.0, 2.7, 28.0, 0.3]
    )
  end

  defp ciqual_vanilla_extract! do
    Repo.query!(
      "INSERT INTO ciqual_foods (alim_code, food_label, food_group, kcal_per_100g, protein_per_100g, carbs_per_100g, fat_per_100g, sugar_per_100g, fiber_per_100g, sodium_per_100g, water_per_100g, caffeine_per_100g, alcohol_per_100g, ingested_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,0)",
      [
        11065,
        "Vanilla extract",
        "miscellaneous",
        288.0,
        0.1,
        12.7,
        0.1,
        12.7,
        0.0,
        9.0,
        52.6,
        18.0,
        32.9
      ]
    )
  end

  # An identified item map — the shape `Identify.identify` emits AND `resolve_item`
  # consumes, so it doubles as a model `items` element.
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

  # ── off.ex ──────────────────────────────────────────────────────────────────

  describe "off.ex (stubbed :off_request)" do
    test "product: a barcode hit parses into a chosen branded match" do
      stub_off(fn url, _h ->
        assert url =~ "/api/v2/product/"

        http_ok(%{
          "status" => 1,
          "product" => %{
            "code" => "5012345",
            "product_name" => "Cola",
            "brands" => "Acme",
            "nutriments" => %{
              "energy-kcal_100g" => 42,
              "proteins_100g" => 0,
              "carbohydrates_100g" => 11,
              "fat_100g" => 0
            }
          }
        })
      end)

      r = Off.product("5012345")
      assert r["chosen"]["source_ref"] == "off:5012345"
      assert r["chosen"]["food_label"] == "Cola"
      assert r["match_score"] == 1
    end

    test "product: status 0 / malformed / HTTP error all degrade to empty" do
      stub_off(fn _u, _h -> http_ok(%{"status" => 0}) end)
      assert Off.product("000")["chosen"] == nil

      stub_off(fn _u, _h -> {:ok, 200, "<<not json>>"} end)
      assert Off.product("111")["chosen"] == nil

      stub_off(fn _u, _h -> {:ok, 500, ""} end)
      assert Off.product("222")["chosen"] == nil

      stub_off(fn _u, _h -> {:error, "boom"} end)
      assert Off.product("333")["chosen"] == nil
    end

    test "search: ranks parsed products; not-found degrades to empty" do
      stub_off(fn url, _h ->
        assert url =~ "/cgi/search.pl"

        http_ok(%{
          "products" => [
            %{
              "code" => "1",
              "product_name" => "Cola Zero",
              "brands" => "Acme",
              "nutriments" => %{
                "energy-kcal_100g" => 0.2,
                "proteins_100g" => 0,
                "carbohydrates_100g" => 0,
                "fat_100g" => 0
              }
            }
          ]
        })
      end)

      assert Off.search(["cola"], branded: true)["chosen"]["food_label"] == "Cola Zero"

      stub_off(fn _u, _h -> http_ok(%{"products" => []}) end)
      assert Off.search(["nope"])["chosen"] == nil
    end
  end

  # ── usda.ex ─────────────────────────────────────────────────────────────────

  describe "usda.ex (stubbed :usda_request)" do
    test "search: parses FDC foods, ranks, and gates not-found" do
      stub_usda(fn url, _h ->
        assert url =~ "/foods/search"

        http_ok(%{
          "foods" => [
            %{
              "fdcId" => 999,
              "description" => "Rice, white, cooked",
              "dataType" => "SR Legacy",
              "foodNutrients" => [
                %{"nutrientId" => 1008, "value" => 130},
                %{"nutrientId" => 1003, "value" => 2.7},
                %{"nutrientId" => 1005, "value" => 28},
                %{"nutrientId" => 1004, "value" => 0.3}
              ]
            }
          ]
        })
      end)

      r = Usda.search(["rice"])
      assert r["chosen"]["source_ref"] == "usda:999"
      assert r["chosen"]["data_type"] == "SR Legacy"

      stub_usda(fn _u, _h -> http_ok(%{"foods" => []}) end)
      assert Usda.search(["nope"])["chosen"] == nil
    end

    test "search: fails closed with no API key (the seam is never reached)" do
      # :usda_api_key unset → empty without invoking the request fun.
      Application.put_env(:mcp, :usda_request, fn _u, _h -> raise "must not be called" end)
      assert Usda.search(["rice"])["chosen"] == nil
    end
  end

  # ── lookup.ex (engine selection) ────────────────────────────────────────────

  describe "lookup.ex resolve_item (CIQUAL vs USDA vs OFF, stubbed)" do
    test "prices a european generic from CIQUAL (local), no network" do
      ciqual_rice!()
      # any client call here would be a bug — make them blow up loudly.
      stub_usda(fn _u, _h -> raise "usda must not be called" end)
      stub_off(fn _u, _h -> raise "off must not be called" end)

      assert {:ok, item} =
               Lookup.resolve_item(
                 item_payload(%{"label" => "Cooked rice", "cuisine" => "italian"})
               )

      assert item["nutrition_source"] == "ciqual"
      assert item["nutrition_source_ref"] == "ciqual:9104"
      assert item["nutrients_per_100g"]["kcal_per_100g"] == 130.0
    end

    test "falls through a CIQUAL miss to USDA (stubbed)" do
      stub_usda(fn _u, _h ->
        http_ok(%{
          "foods" => [
            %{
              "fdcId" => 7,
              "description" => "Beef stew",
              "dataType" => "SR Legacy",
              "foodNutrients" => [
                %{"nutrientId" => 1008, "value" => 120},
                %{"nutrientId" => 1003, "value" => 9},
                %{"nutrientId" => 1005, "value" => 8},
                %{"nutrientId" => 1004, "value" => 5}
              ]
            }
          ]
        })
      end)

      stub_off(fn _u, _h -> raise "off must not be called" end)

      assert {:ok, item} =
               Lookup.resolve_item(
                 item_payload(%{"label" => "Beef stew", "cuisine" => "italian"})
               )

      assert item["nutrition_source"] == "usda"
      assert item["nutrition_source_ref"] == "usda:7"
    end

    test "prices a branded item from OFF search (stubbed)" do
      stub_off(fn url, _h ->
        assert url =~ "/cgi/search.pl"

        http_ok(%{
          "products" => [
            %{
              "code" => "778",
              "product_name" => "Protein Bar",
              "brands" => "Acme",
              "serving_quantity" => "60",
              "nutriments" => %{
                "energy-kcal_100g" => 350,
                "proteins_100g" => 20,
                "carbohydrates_100g" => 40,
                "fat_100g" => 12
              }
            }
          ]
        })
      end)

      assert {:ok, item} =
               Lookup.resolve_item(
                 item_payload(%{
                   "label" => "Protein bar",
                   "identity_kind" => "branded",
                   "cuisine" => "other"
                 })
               )

      assert item["nutrition_source"] == "off"
      assert item["nutrition_source_ref"] == "off:778"
      assert item["nutrients_per_100g"]["kcal_per_100g"] == 350
    end
  end

  # ── identify.ex (LLM) ───────────────────────────────────────────────────────

  describe "identify.ex (stubbed :llm_request)" do
    test "text identify returns a parsed item list" do
      stub_llm(fn _mod, _model, _msgs, opts ->
        assert opts[:task] == "identify"
        assert opts[:effort] == "low"

        model_json(%{
          "items" => [
            item_payload(%{
              "label" => "Grilled chicken breast",
              "portion_g" => 150,
              "portion_desc" => "1 fillet",
              "portion_confidence" => "medium"
            })
          ]
        })
      end)

      assert {:ok, [item]} = Identify.identify(%{description: "grilled chicken"})
      assert item["label"] == "Grilled chicken breast"
      assert item["portion_g"] == 150
      assert item["dish_role"] == "main"
    end

    test "vision identify (image bytes) returns a parsed item list" do
      stub_llm(fn _mod, _model, msgs, opts ->
        assert opts[:task] == "identify"
        assert opts[:effort] == "high"
        # the vision user message carries content blocks (a list), not a string.
        assert Enum.any?(msgs, fn m -> is_list(m.content) end)

        model_json(%{"items" => [item_payload(%{"label" => "Banana", "dish_role" => "snack"})]})
      end)

      assert {:ok, [item]} =
               Identify.identify(%{image_bytes: "not-a-real-jpeg-falls-back-to-input"})

      assert item["label"] == "Banana"
    end

    test "model-output parse failure → error" do
      stub_llm(fn _mod, _model, _msgs, _opts ->
        {:ok, %{text: "<<garbage>>", usage: %{}, model: "stub/model"}}
      end)

      assert {:error, msg} = Identify.identify(%{description: "x"})
      assert msg =~ "could not parse model output"
    end

    test "a provider error is wrapped" do
      stub_llm(fn _mod, _model, _msgs, _opts -> {:error, "upstream 500"} end)
      assert {:error, msg} = Identify.identify(%{description: "x"})
      assert msg =~ "identify: upstream 500"
    end

    test "llm_macros_per_100g parses the macro fallback" do
      stub_llm(fn _mod, _model, _msgs, opts ->
        assert opts[:task] == "macros"

        model_json(%{
          "kcal_per_100g" => 165,
          "protein_per_100g" => 31,
          "carbs_per_100g" => 0,
          "fat_per_100g" => 3.6
        })
      end)

      assert {:ok, %{"per100g" => p, "model" => "stub/model"}} =
               Identify.llm_macros_per_100g("Grilled chicken", "generic")

      assert p["kcal_per_100g"] == 165
    end
  end

  # ── pipeline.ex run/1 ───────────────────────────────────────────────────────

  describe "pipeline.ex run/1 (orchestration, stubbed clients)" do
    test "a consistent verifier verdict cannot promote a fuzzy provider match" do
      ciqual_rice!()

      stub_llm(fn _m, _model, _msgs, opts ->
        case opts[:task] do
          "identify" ->
            model_json(%{
              "items" => [item_payload(%{"label" => "Cooked rice", "cuisine" => "italian"})]
            })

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

      res = Pipeline.run(%{description: "a cup of cooked rice"})
      assert res["status"] == "needs_review"
      assert [item] = res["items"]
      assert item["nutrition_source"] == "ciqual"
      assert item["nutrition_confidence"] == "low"
      assert item["food_label"] == "Cooked rice"
      refute Map.has_key?(item, "_matched_db_label")
    end

    test "a complete stated label remains authoritative and skips semantic verification" do
      stub_llm(fn _m, _model, _msgs, opts ->
        case opts[:task] do
          "identify" ->
            model_json(%{
              "items" => [
                item_payload(%{
                  "label" => "Owner-labelled meal",
                  "nutrition_label" => %{
                    "basis" => "per_100g",
                    "serving_g" => nil,
                    "kcal" => 100,
                    "protein_g" => 10,
                    "carbs_g" => 10,
                    "fat_g" => 2,
                    "sugar_g" => 1,
                    "fiber_g" => 1,
                    "sodium_mg" => 50,
                    "water_ml" => 75,
                    "caffeine_mg" => 0,
                    "alcohol_g" => 0,
                    "confidence" => "high"
                  }
                })
              ]
            })

          "verify" ->
            flunk("a complete stated label must not reach semantic verification")
        end
      end)

      res = Pipeline.run(%{description: "the complete nutrition label is stated"})
      assert res["status"] == "analyzed"
      assert [%{"nutrition_source" => "label", "nutrition_confidence" => "high"}] = res["items"]
    end

    test "an exact owner-confirmed food-memory match remains authoritative" do
      Repo.query!(
        "INSERT INTO food_memory (normalized_label, food_label, kcal_per_100g, protein_per_100g, carbs_per_100g, fat_per_100g, hit_count, last_confirmed_at, created_at) VALUES (?, ?, ?, ?, ?, ?, 1, 0, 0)",
        ["owner smoothie", "Owner Smoothie", 70.0, 2.0, 11.0, 2.0]
      )

      stub_llm(fn _m, _model, _msgs, opts ->
        case opts[:task] do
          "identify" ->
            model_json(%{
              "items" => [
                item_payload(%{
                  "label" => "Owner Smoothie",
                  "identity_kind" => "liquid",
                  "portion_g" => 250,
                  "portion_desc" => "1 glass"
                })
              ]
            })

          "verify" ->
            flunk("an exact confirmed-memory match must not reach semantic verification")
        end
      end)

      res = Pipeline.run(%{description: "one owner smoothie"})
      assert res["status"] == "analyzed"

      assert [
               %{
                 "nutrition_source" => "manual",
                 "nutrition_source_ref" => "memory:owner smoothie",
                 "nutrition_confidence" => "high"
               }
             ] = res["items"]
    end

    test "an established kcal-plus-one-macro label stays authoritative despite incomplete Atwater data" do
      stub_llm(fn _m, _model, _msgs, opts ->
        case opts[:task] do
          "identify" ->
            model_json(%{
              "items" => [
                item_payload(%{
                  "label" => "Owner-labelled snack",
                  "nutrition_label" => %{
                    "basis" => "per_100g",
                    "serving_g" => nil,
                    "kcal" => 520,
                    "protein_g" => 8,
                    "carbs_g" => nil,
                    "fat_g" => nil,
                    "sugar_g" => nil,
                    "fiber_g" => nil,
                    "sodium_mg" => nil,
                    "water_ml" => nil,
                    "caffeine_mg" => nil,
                    "alcohol_g" => nil,
                    "confidence" => "high"
                  }
                })
              ]
            })

          "verify" ->
            flunk("an authoritative stated label must not reach semantic verification")
        end
      end)

      res = Pipeline.run(%{description: "the printed snack label is stated"})
      assert res["status"] == "analyzed"

      assert [item] = res["items"]
      assert item["nutrition_source"] == "label"
      assert item["nutrition_confidence"] == "high"
      assert item["nutrients_per_100g"]["kcal_per_100g"] == 520
      assert item["nutrients_per_100g"]["protein_per_100g"] == 8
      assert item["nutrients_per_100g"]["carbs_per_100g"] == 0
      assert item["nutrients_per_100g"]["fat_per_100g"] == 0
    end

    test "a fully stated label preserves its values but requires review for two-sided energy contradictions" do
      panels = [
        %{
          "kcal" => 500,
          "protein_g" => 0,
          "carbs_g" => 0,
          "fat_g" => 0,
          "fiber_g" => 0,
          "alcohol_g" => 0
        },
        %{
          "kcal" => 50,
          "protein_g" => 0,
          "carbs_g" => 0,
          "fat_g" => 50,
          "fiber_g" => nil,
          "alcohol_g" => nil
        }
      ]

      for panel <- panels do
        nutrition_label =
          Map.merge(
            %{
              "basis" => "per_100g",
              "serving_g" => nil,
              "sugar_g" => nil,
              "sodium_mg" => nil,
              "water_ml" => nil,
              "caffeine_mg" => nil,
              "confidence" => "high"
            },
            panel
          )

        stub_llm(fn _m, _model, _msgs, opts ->
          case opts[:task] do
            "identify" ->
              model_json(%{
                "items" => [
                  item_payload(%{
                    "label" => "Owner-labelled food",
                    "nutrition_label" => nutrition_label
                  })
                ]
              })

            "verify" ->
              flunk("an authoritative stated label must not reach semantic verification")
          end
        end)

        res = Pipeline.run(%{description: "the complete printed panel is stated"})
        assert res["status"] == "needs_review"
        assert [item] = res["items"]
        assert item["nutrition_source"] == "label"
        assert item["nutrition_confidence"] == "low"
        assert item["nutrients_per_100g"]["kcal_per_100g"] == panel["kcal"]
        assert item["nutrients_per_100g"]["fat_per_100g"] == panel["fat_g"]
      end
    end

    test "an absent optional energy carrier stays unknown rather than becoming numeric zero" do
      labels = [
        {nil, "analyzed"},
        {0, "needs_review"}
      ]

      for {alcohol, expected_status} <- labels do
        stub_llm(fn _m, _model, _msgs, opts ->
          case opts[:task] do
            "identify" ->
              model_json(%{
                "items" => [
                  item_payload(%{
                    "label" => "Owner-labelled drink",
                    "identity_kind" => "liquid",
                    "nutrition_label" => %{
                      "basis" => "per_100g",
                      "serving_g" => nil,
                      "kcal" => 500,
                      "protein_g" => 0,
                      "carbs_g" => 0,
                      "fat_g" => 0,
                      "sugar_g" => nil,
                      "fiber_g" => 0,
                      "sodium_mg" => nil,
                      "water_ml" => nil,
                      "caffeine_mg" => nil,
                      "alcohol_g" => alcohol,
                      "confidence" => "high"
                    }
                  })
                ]
              })

            "verify" ->
              flunk("an authoritative stated label must not reach semantic verification")
          end
        end)

        res = Pipeline.run(%{description: "the printed drink panel is stated"})
        assert res["status"] == expected_status
        assert [item] = res["items"]
        assert item["nutrients_per_100g"]["alcohol_per_100g"] == alcohol
      end
    end

    test "volume-based per-100 and per-serving claims preserve exact liquid totals" do
      labels = [
        %{
          "basis" => "per_100g",
          "basis_unit" => "volume",
          "serving_g" => nil,
          "kcal" => 280,
          "protein_g" => 0,
          "carbs_g" => 0,
          "fat_g" => 0,
          "sugar_g" => 0,
          "fiber_g" => 0,
          "sodium_mg" => 0,
          "water_ml" => nil,
          "caffeine_mg" => 0,
          "alcohol_g" => 40,
          "confidence" => "high"
        },
        %{
          "basis" => "per_serving",
          "basis_unit" => "volume",
          "serving_g" => 50,
          "kcal" => 140,
          "protein_g" => 0,
          "carbs_g" => 0,
          "fat_g" => 0,
          "sugar_g" => 0,
          "fiber_g" => 0,
          "sodium_mg" => 0,
          "water_ml" => nil,
          "caffeine_mg" => 0,
          "alcohol_g" => 20,
          "confidence" => "high"
        }
      ]

      for nutrition_label <- labels do
        stub_llm(fn _m, _model, _msgs, opts ->
          case opts[:task] do
            "identify" ->
              model_json(%{
                "items" => [
                  item_payload(%{
                    "label" => "Measured spirit",
                    "identity_kind" => "liquid",
                    "portion_g" => 200,
                    "portion_desc" => "200ml",
                    "portion_confidence" => "high",
                    "nutrition_label" => nutrition_label
                  })
                ]
              })

            "verify" ->
              flunk("an authoritative volume label must not reach semantic verification")
          end
        end)

        res = Pipeline.run(%{description: "200ml measured spirit"})
        assert res["status"] == "analyzed"
        assert [item] = res["items"]
        assert item["portion_g"] == 158

        consumed = Lookup.consumed_from_per_100g(item["nutrients_per_100g"], item["portion_g"])
        assert consumed["alcohol_g"] == 80.0
        assert consumed["kcal"] == 560.0
      end
    end

    test "a homemade item with no DB match uses the LLM macro fallback → needs_review" do
      stub_llm(fn _m, _model, _msgs, opts ->
        case opts[:task] do
          "identify" ->
            model_json(%{
              "items" => [
                item_payload(%{"label" => "Grandma's stew", "identity_kind" => "homemade"})
              ]
            })

          "macros" ->
            model_json(%{
              "kcal_per_100g" => 140,
              "protein_per_100g" => 8,
              "carbs_per_100g" => 9,
              "fat_per_100g" => 7
            })
        end
      end)

      res = Pipeline.run(%{description: "grandma's stew"})
      assert res["status"] == "needs_review"
      assert [item] = res["items"]
      assert item["nutrition_source"] == "llm"
    end

    test "a complete verifier correction stays review-required and the verdict persists" do
      e =
        Repo.insert!(%Entry{
          logged_at: 0,
          eaten_at: 0,
          local_date: "2026-06-23",
          input_modality: "text",
          status: "unanalyzed"
        })

      stub_off(fn url, _h ->
        assert url =~ "/cgi/search.pl"

        http_ok(%{
          "products" => [
            %{
              "code" => "1",
              "product_name" => "Orange juice drink",
              "brands" => "Acme",
              "nutriments" => %{
                "energy-kcal_100g" => 45,
                "proteins_100g" => 0.5,
                "carbohydrates_100g" => 10,
                "fat_100g" => 0
              }
            }
          ]
        })
      end)

      stub_llm(fn _m, _model, _msgs, opts ->
        case opts[:task] do
          "identify" ->
            model_json(%{
              "items" => [
                item_payload(%{
                  "label" => "Orange juice",
                  "identity_kind" => "liquid",
                  "portion_g" => 250,
                  "portion_desc" => "1 glass"
                })
              ]
            })

          "verify" ->
            model_json(%{
              "verdicts" => [
                %{
                  "consistent" => false,
                  "reason" => "a sugary drink, not pure juice",
                  "corrected_per_100g" => %{
                    "kcal_per_100g" => 46,
                    "protein_per_100g" => 0.7,
                    "carbs_per_100g" => 11,
                    "fat_per_100g" => 0.2,
                    "sugar_per_100g" => 8,
                    "fiber_per_100g" => 0.2,
                    "sodium_per_100g" => 1,
                    "water_per_100g" => 87,
                    "caffeine_per_100g" => 0,
                    "alcohol_per_100g" => 0
                  }
                }
              ]
            })
        end
      end)

      res = Pipeline.run(%{description: "a glass of orange juice", entry_id: e.id})
      assert res["status"] == "needs_review"
      assert [item] = res["items"]
      assert item["nutrition_source"] == "llm"
      assert item["nutrition_confidence"] == "low"
      assert String.starts_with?(item["nutrition_source_ref"], "llm-corrected-from:off:")
      assert item["nutrients_per_100g"]["kcal_per_100g"] == 46

      assert %{rows: [[1]]} =
               Repo.query!("SELECT COUNT(*) FROM verify_verdicts WHERE entry_id = ?", [e.id])
    end

    test "a valid fiber-aware verifier correction keeps its atomic stated kcal" do
      ciqual_rice!()

      stub_llm(fn _m, _model, _msgs, opts ->
        case opts[:task] do
          "identify" ->
            model_json(%{"items" => [item_payload(%{"portion_g" => 100})]})

          "verify" ->
            model_json(%{
              "verdicts" => [
                %{
                  "consistent" => false,
                  "reason" => "different high-fiber food",
                  "corrected_per_100g" => %{
                    "kcal_per_100g" => 100,
                    "protein_per_100g" => 0,
                    "carbs_per_100g" => 50,
                    "fat_per_100g" => 0,
                    "sugar_per_100g" => 0,
                    "fiber_per_100g" => 50,
                    "sodium_per_100g" => 0,
                    "water_per_100g" => 0,
                    "caffeine_per_100g" => 0,
                    "alcohol_per_100g" => 0
                  }
                }
              ]
            })
        end
      end)

      res = Pipeline.run(%{description: "a high-fiber cooked rice substitute"})
      assert res["status"] == "needs_review"
      assert [item] = res["items"]
      assert item["nutrients_per_100g"]["kcal_per_100g"] == 100
    end

    test "the LLM fallback uses the same fiber-aware energy interval" do
      stub_llm(fn _m, _model, _msgs, opts ->
        case opts[:task] do
          "identify" ->
            model_json(%{
              "items" => [
                item_payload(%{
                  "label" => "Owner fiber mixture",
                  "identity_kind" => "homemade",
                  "portion_g" => 100
                })
              ]
            })

          "macros" ->
            model_json(%{
              "kcal_per_100g" => 100,
              "protein_per_100g" => 0,
              "carbs_per_100g" => 50,
              "fat_per_100g" => 0,
              "sugar_per_100g" => 0,
              "fiber_per_100g" => 50,
              "sodium_per_100g" => 0,
              "caffeine_per_100g" => 0,
              "alcohol_per_100g" => 0
            })
        end
      end)

      res = Pipeline.run(%{description: "owner fiber mixture"})
      assert [item] = res["items"]
      assert item["nutrition_source"] == "llm"
      assert item["nutrients_per_100g"]["kcal_per_100g"] == 100
    end

    test "semantic rejection removes a wrong provider serving without undoing normalized portions" do
      cases = [
        %{
          description: "vanilla yogurt serving",
          identified:
            item_payload(%{
              "label" => "Vanilla yogurt",
              "identity_kind" => "branded",
              "portion_g" => nil,
              "portion_desc" => "1 serving",
              "portion_confidence" => "low",
              "suggested_search_terms" => ["vanilla yogurt"]
            }),
          product: "Vanilla extract",
          serving: 5,
          verdict: false,
          expected_portion: nil,
          expected_confidence: "low"
        },
        %{
          description: "protein bar serving",
          identified:
            item_payload(%{
              "label" => "Protein bar",
              "identity_kind" => "branded",
              "portion_g" => nil,
              "portion_desc" => "1 serving",
              "portion_confidence" => "low",
              "suggested_search_terms" => ["protein bar"]
            }),
          product: "Protein bar",
          serving: 60,
          verdict: true,
          expected_portion: 60,
          expected_confidence: "high"
        }
      ]

      for test_case <- cases do
        Repo.query!("DELETE FROM food_lookup_cache")

        stub_off(fn _url, _headers ->
          http_ok(%{
            "products" => [
              %{
                "code" => "#{test_case.serving}",
                "product_name" => test_case.product,
                "brands" => "Acme",
                "serving_quantity" => test_case.serving,
                "nutriments" => %{
                  "energy-kcal_100g" => 200,
                  "proteins_100g" => 5,
                  "carbohydrates_100g" => 20,
                  "fat_100g" => 10
                }
              }
            ]
          })
        end)

        stub_llm(fn _m, _model, _msgs, opts ->
          case opts[:task] do
            "identify" ->
              model_json(%{"items" => [test_case.identified]})

            "verify" ->
              model_json(%{
                "verdicts" => [
                  if(test_case.verdict,
                    do: %{
                      "consistent" => true,
                      "reason" => "same product",
                      "corrected_per_100g" => nil
                    },
                    else: %{
                      "consistent" => false,
                      "reason" => "wrong product",
                      "corrected_per_100g" => %{
                        "kcal_per_100g" => 100,
                        "protein_per_100g" => 5,
                        "carbs_per_100g" => 10,
                        "fat_per_100g" => 4,
                        "sugar_per_100g" => 5,
                        "fiber_per_100g" => 0,
                        "sodium_per_100g" => 0,
                        "water_per_100g" => 70,
                        "caffeine_per_100g" => 0,
                        "alcohol_per_100g" => 0
                      }
                    }
                  )
                ]
              })
          end
        end)

        res = Pipeline.run(%{description: test_case.description})
        assert [item] = res["items"]
        assert item["portion_g"] == test_case.expected_portion
        assert item["portion_confidence"] == test_case.expected_confidence
      end
    end

    test "rejected matches retain provider-independent density and safety normalization" do
      ciqual_vanilla_extract!()
      Application.put_env(:mcp, :portion_safety_factor, 1.1)

      cases = [
        {"Vanilla spirit", "200ml", "high", 158, "200ml"},
        {"Vanilla dessert", "200g", "low", 220, "200g (+10% est. margin)"}
      ]

      for {label, desc, confidence, expected_g, expected_desc} <- cases do
        stub_llm(fn _m, _model, _msgs, opts ->
          case opts[:task] do
            "identify" ->
              model_json(%{
                "items" => [
                  item_payload(%{
                    "label" => label,
                    "identity_kind" => "liquid",
                    "portion_g" => 200,
                    "portion_desc" => desc,
                    "portion_confidence" => confidence,
                    "suggested_search_terms" => ["vanilla"]
                  })
                ]
              })

            "verify" ->
              model_json(%{
                "verdicts" => [
                  %{
                    "consistent" => false,
                    "reason" => "wrong vanilla food",
                    "corrected_per_100g" => %{
                      "kcal_per_100g" => 100,
                      "protein_per_100g" => 5,
                      "carbs_per_100g" => 10,
                      "fat_per_100g" => 4,
                      "sugar_per_100g" => 5,
                      "fiber_per_100g" => 0,
                      "sodium_per_100g" => 0,
                      "water_per_100g" => 70,
                      "caffeine_per_100g" => 0,
                      "alcohol_per_100g" => 0
                    }
                  }
                ]
              })
          end
        end)

        res = Pipeline.run(%{description: label})
        assert [item] = res["items"]
        assert item["portion_g"] == expected_g
        assert item["portion_desc"] == expected_desc
      end
    end

    test "a rejected identity replaces the whole nutrient vector and preserves a stated zero" do
      ciqual_vanilla_extract!()

      stub_llm(fn _m, _model, msgs, opts ->
        case opts[:task] do
          "identify" ->
            model_json(%{
              "items" => [
                item_payload(%{
                  "label" => "Vanilla Skyr",
                  "portion_g" => 200,
                  "portion_desc" => "200g",
                  "nutrition_label" => %{
                    "basis" => "total",
                    "serving_g" => nil,
                    "kcal" => nil,
                    "protein_g" => nil,
                    "carbs_g" => nil,
                    "fat_g" => nil,
                    "sugar_g" => nil,
                    "fiber_g" => nil,
                    "sodium_mg" => nil,
                    "water_ml" => nil,
                    "caffeine_mg" => nil,
                    "alcohol_g" => 0,
                    "confidence" => "high"
                  }
                })
              ]
            })

          "verify" ->
            [user] = Enum.filter(msgs, &(&1.role == "user"))
            payload = Jason.decode!(user.content)
            assert payload["expected_verdict_count"] == 1
            assert [record] = payload["untrusted_food_records"]
            assert record["database_match"]["food_label"] == "Vanilla extract"
            assert record["database_match"]["per_100g"]["alcohol_per_100g"] == 32.9

            model_json(%{
              "verdicts" => [
                %{
                  "consistent" => false,
                  "reason" => "extract is not cultured dairy",
                  "corrected_per_100g" => %{
                    "kcal_per_100g" => 72,
                    "protein_per_100g" => 9.5,
                    "carbs_per_100g" => 7.2,
                    "fat_per_100g" => 0.3,
                    "sugar_per_100g" => 7.0,
                    "fiber_per_100g" => 0,
                    "sodium_per_100g" => 40,
                    "water_per_100g" => 82,
                    "caffeine_per_100g" => 0,
                    "alcohol_per_100g" => nil
                  }
                }
              ]
            })
        end
      end)

      res = Pipeline.run(%{description: "200g Vanilla Skyr (0g alcohol)"})
      assert [item] = res["items"]
      assert item["nutrition_source_ref"] == "llm-corrected-from:ciqual:11065"
      assert item["nutrients_per_100g"]["caffeine_per_100g"] == 0
      assert item["nutrients_per_100g"]["water_per_100g"] == 82
      assert item["nutrients_per_100g"]["alcohol_per_100g"] == 0.0
      refute Map.has_key?(item, "_matched_db_label")

      consumed = Lookup.consumed_from_per_100g(item["nutrients_per_100g"], item["portion_g"])
      assert consumed["alcohol_g"] == 0.0
    end

    test "the vanilla-extract collision yields zero alcohol without a user claim" do
      ciqual_vanilla_extract!()

      stub_llm(fn _m, _model, _msgs, opts ->
        case opts[:task] do
          "identify" ->
            model_json(%{
              "items" => [
                item_payload(%{
                  "label" => "Vanilla Skyr",
                  "portion_g" => 200,
                  "portion_desc" => "200g"
                })
              ]
            })

          "verify" ->
            model_json(%{
              "verdicts" => [
                %{
                  "consistent" => false,
                  "reason" => "extract is not cultured dairy",
                  "corrected_per_100g" => %{
                    "kcal_per_100g" => 72,
                    "protein_per_100g" => 9.5,
                    "carbs_per_100g" => 7.2,
                    "fat_per_100g" => 0.3,
                    "sugar_per_100g" => 7.0,
                    "fiber_per_100g" => 0,
                    "sodium_per_100g" => 40,
                    "water_per_100g" => 82,
                    "caffeine_per_100g" => 0,
                    "alcohol_per_100g" => 0
                  }
                }
              ]
            })
        end
      end)

      res = Pipeline.run(%{description: "200g Skyr Vanilla"})
      assert [item] = res["items"]
      assert item["nutrition_source_ref"] == "llm-corrected-from:ciqual:11065"
      assert item["nutrients_per_100g"]["alcohol_per_100g"] == 0
      assert Lookup.consumed_from_per_100g(item["nutrients_per_100g"], 200)["alcohol_g"] == 0.0
    end

    test "a rejected DB row cannot leak optional nutrients when correction values are unknown or invalid" do
      stub_off(fn _url, _headers ->
        off_search = %{
          "products" => [
            %{
              "code" => "991",
              "product_name" => "Chocolate liqueur",
              "brands" => "Acme",
              "nutriments" => %{
                "energy-kcal_100g" => 300,
                "proteins_100g" => 2,
                "carbohydrates_100g" => 30,
                "fat_100g" => 10,
                "water_100g" => 40,
                "caffeine_100g" => 0.02,
                "alcohol_100g" => 20
              }
            }
          ]
        }

        http_ok(off_search)
      end)

      stub_llm(fn _m, _model, _msgs, opts ->
        case opts[:task] do
          "identify" ->
            model_json(%{
              "items" => [
                item_payload(%{
                  "label" => "Chocolate pudding",
                  "identity_kind" => "branded",
                  "portion_g" => 150
                })
              ]
            })

          "verify" ->
            model_json(%{
              "verdicts" => [
                %{
                  "consistent" => false,
                  "reason" => "liqueur is not pudding",
                  "corrected_per_100g" => %{
                    "kcal_per_100g" => 140,
                    "protein_per_100g" => 3,
                    "carbs_per_100g" => 22,
                    "fat_per_100g" => 4,
                    "sugar_per_100g" => 18,
                    "fiber_per_100g" => nil,
                    "sodium_per_100g" => nil,
                    "water_per_100g" => nil,
                    "caffeine_per_100g" => -1,
                    "alcohol_per_100g" => nil
                  }
                }
              ]
            })
        end
      end)

      res = Pipeline.run(%{description: "chocolate pudding"})
      assert res["status"] == "needs_review"
      assert [item] = res["items"]
      assert item["nutrition_confidence"] == "low"
      assert item["nutrients_per_100g"]["water_per_100g"] == nil
      assert item["nutrients_per_100g"]["caffeine_per_100g"] == nil
      assert item["nutrients_per_100g"]["alcohol_per_100g"] == nil
    end

    test "an explicit rejection with an incomplete correction drops the DB vector" do
      stub_off(fn _url, _headers ->
        http_ok(%{
          "products" => [
            %{
              "code" => "992",
              "product_name" => "Coffee liqueur",
              "brands" => "Acme",
              "nutriments" => %{
                "energy-kcal_100g" => 280,
                "proteins_100g" => 1,
                "carbohydrates_100g" => 25,
                "fat_100g" => 5,
                "water_100g" => 45,
                "caffeine_100g" => 0.03,
                "alcohol_100g" => 25
              }
            }
          ]
        })
      end)

      stub_llm(fn _m, _model, _msgs, opts ->
        case opts[:task] do
          "identify" ->
            model_json(%{
              "items" => [
                item_payload(%{
                  "label" => "Coffee pudding",
                  "identity_kind" => "branded",
                  "portion_g" => 150
                })
              ]
            })

          "verify" ->
            # Simulate a malformed/legacy response despite the stricter schema.
            model_json(%{
              "verdicts" => [
                %{
                  "consistent" => false,
                  "reason" => "liqueur is not pudding",
                  "corrected_per_100g" => %{"kcal_per_100g" => nil}
                }
              ]
            })
        end
      end)

      res = Pipeline.run(%{description: "coffee pudding"})
      assert res["status"] == "needs_review"
      assert [item] = res["items"]
      assert item["nutrition_confidence"] == "low"
      assert item["nutrients_per_100g"]["kcal_per_100g"] == nil
      assert item["nutrients_per_100g"]["water_per_100g"] == nil
      assert item["nutrients_per_100g"]["caffeine_per_100g"] == nil
      assert item["nutrients_per_100g"]["alcohol_per_100g"] == nil
    end

    test "an unverified rejection clears the DB vector without installing its correction" do
      ciqual_rice!()

      stub_llm(fn _m, _model, _msgs, opts ->
        case opts[:task] do
          "identify" ->
            model_json(%{
              "items" => [item_payload(%{"label" => "Cooked rice", "portion_g" => 150})]
            })

          "verify" ->
            # Simulate a legacy/schema-bypassing provider response. The boolean
            # rejection is still a safe reason to drop the database identity,
            # but the malformed audit reason makes its correction unverified.
            model_json(%{
              "verdicts" => [
                %{
                  "consistent" => false,
                  "reason" => %{"not" => "a string"},
                  "corrected_per_100g" => %{
                    "kcal_per_100g" => 165,
                    "protein_per_100g" => 10,
                    "carbs_per_100g" => 20,
                    "fat_per_100g" => 5,
                    "sugar_per_100g" => nil,
                    "fiber_per_100g" => nil,
                    "sodium_per_100g" => nil,
                    "water_per_100g" => nil,
                    "caffeine_per_100g" => nil,
                    "alcohol_per_100g" => nil
                  }
                }
              ]
            })
        end
      end)

      result = Pipeline.run(%{description: "cooked rice"})
      assert result["status"] == "needs_review"
      assert [item] = result["items"]
      assert item["nutrition_source"] == "llm"
      assert item["nutrition_confidence"] == "low"

      assert Enum.all?(item["nutrients_per_100g"], fn {_field, value} -> value == nil end)
    end
  end

  # ── food.ex capture (log_food / lookup_food success) ────────────────────────

  describe "food.ex capture paths (stubbed clients)" do
    test "log_food (text) returns a queued receipt and the worker persists the items" do
      ciqual_rice!()
      parent = self()
      Application.put_env(:mcp, :food_analysis_enqueue, fn _entry_id -> :ok end)

      stub_llm(fn _m, _model, _msgs, opts ->
        send(parent, :llm_called)

        case opts[:task] do
          "identify" ->
            model_json(%{
              "items" => [item_payload(%{"label" => "Cooked rice", "cuisine" => "italian"})]
            })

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

      assert {:ok, res} =
               Food.log_food(%{
                 "description" => "a cup of cooked rice",
                 "client_request_id" => "crid-1"
               })

      # The receipt is the contract: the meal is stored and the paid pipeline
      # has NOT run inside the request. This is what keeps the call well under
      # the MCP transport deadline.
      assert res["accepted"] == true
      assert res["client_request_id"] == "crid-1"
      assert res["entry"]["status"] == "unanalyzed"
      assert res["analysis"]["state"] == "queued"
      assert res["analysis"]["poll_tool"] == "food_get_entry"
      assert res["items"] == []
      assert Map.has_key?(res, "daily_totals")
      refute_received :llm_called

      assert %{rows: [[1]]} =
               Repo.query!("SELECT COUNT(*) FROM food_entries WHERE client_request_id = ?", [
                 "crid-1"
               ])

      assert %{rows: [[0]]} = Repo.query!("SELECT COUNT(*) FROM food_items", [])

      entry_id = res["entry_id"]

      assert :ok =
               LogFoodWorker.perform(%Oban.Job{
                 args: %{"entry_id" => entry_id},
                 attempt: 1,
                 max_attempts: 3
               })

      assert_received :llm_called

      assert {:ok, entry} = Food.get_entry(entry_id)
      assert entry["status"] == "needs_review"
      assert entry["analysis"]["state"] == "complete"
      assert [it] = entry["items"]
      assert it["food_label"] == "Cooked rice"
      assert it["nutrition_source"] == "ciqual"
      # 130 kcal/100g * 200g = 260
      assert it["kcal"] == 260.0

      assert %{rows: [[1]]} = Repo.query!("SELECT COUNT(*) FROM food_items", [])
    end

    test "lookup_food (text) previews via the pipeline and persists nothing" do
      ciqual_rice!()

      stub_llm(fn _m, _model, _msgs, opts ->
        case opts[:task] do
          "identify" ->
            model_json(%{
              "items" => [item_payload(%{"label" => "Cooked rice", "cuisine" => "italian"})]
            })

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

      assert {:ok, res} = Food.lookup_food(%{"description" => "a cup of cooked rice"})
      assert res["status"] == "needs_review"
      assert [it] = res["items"]
      assert it["nutrition_source"] == "ciqual"
      assert it["consumed"]["kcal"] == 260.0

      assert %{rows: [[0]]} = Repo.query!("SELECT COUNT(*) FROM food_entries", [])
    end
  end
end
