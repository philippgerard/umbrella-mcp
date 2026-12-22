# Food tools. Scope split: food:read (browse the adopted foodlog.db, lookups via
# USDA/OFF, history and analytics) vs food:write (the capture path — log_food via
# LLM/photo, barcode, weight/water — plus goals, profile and entry/item edits).

defmodule Mcp.Food.ToolUtil do
  @moduledoc false
  alias Anubis.Server.Response

  def s(params), do: Map.new(params, fn {k, v} -> {to_string(k), v} end)
  def json(data, frame), do: {:reply, Response.json(Response.tool(), data), frame}
  def err(msg, frame), do: {:reply, Response.error(Response.tool(), msg), frame}

  @doc "Resolve a window spec from tool params: explicit start+end range, else the `window` preset (default 7d)."
  def window_arg(p) do
    if p["start"] && p["end"], do: %{start: p["start"], end: p["end"]}, else: p["window"] || "7d"
  end
end

defmodule Mcp.Tools.FoodGetDaySummary do
  @moduledoc "Nutrition totals for a day (default today) — kcal + macros summed across that day's entries, the active goal, and what's remaining. When the health context has TRAINING workouts for the day (strength/cardio/hiit — walking and mobility never count), the response also carries activity_adjustment (the workout eat-back: extra kcal = 60% of net training burn, capped; per-kind protein + carb bonuses) plus adjusted_goals / adjusted_remaining layered on the UNCHANGED base goal. The bonus grows as workouts sync in during the day, so a morning remaining is not final. A zero adjustment on an active day echoes non_training_kcal/non_training_kinds — activity that happened but never earns (walking, mobility). activity_adjustment_unavailable:true means the health read failed — not that there was no workout."
  use Anubis.Server.Component, type: :tool, scopes: ["food:read"]
  use Mcp.Tool
  import Mcp.Food.ToolUtil
  @impl Mcp.Tool
  def name, do: "food.get_day_summary"
  @impl Mcp.Tool
  def scopes, do: ["food:read"]

  schema do
    field :date, :string, required: false, description: "Local date YYYY-MM-DD (default today)."
  end

  @impl true
  def execute(params, frame), do: json(Mcp.Food.day_summary(s(params)["date"]), frame)
end

defmodule Mcp.Tools.FoodGetEntries do
  @moduledoc "List food entries for a day (default today) or a date range, newest first."
  use Anubis.Server.Component, type: :tool, scopes: ["food:read"]
  use Mcp.Tool
  import Mcp.Food.ToolUtil
  @impl Mcp.Tool
  def name, do: "food.get_entries"
  @impl Mcp.Tool
  def scopes, do: ["food:read"]

  schema do
    field :date, :string, required: false, description: "Single local date YYYY-MM-DD."
    field :start, :string, required: false, description: "Range start local date (inclusive)."
    field :end, :string, required: false, description: "Range end local date (inclusive)."

    field :status, :string,
      required: false,
      description: "Filter: analyzed|needs_review|partial|unanalyzed|failed."

    field :limit, :integer, required: false, description: "Max entries (default 50, max 200)."
  end

  @impl true
  def execute(params, frame) do
    p = s(params)

    opts =
      %{
        date: p["date"],
        start: p["start"],
        end: p["end"],
        status: p["status"],
        limit: p["limit"]
      }
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()

    json(%{"entries" => Mcp.Food.list_entries(opts)}, frame)
  end
end

defmodule Mcp.Tools.FoodGetEntry do
  @moduledoc "A single food entry with its line items (per-item macros, portions, sources)."
  use Anubis.Server.Component, type: :tool, scopes: ["food:read"]
  use Mcp.Tool
  import Mcp.Food.ToolUtil
  @impl Mcp.Tool
  def name, do: "food.get_entry"
  @impl Mcp.Tool
  def scopes, do: ["food:read"]

  schema do
    field :id, :integer, required: true, description: "Entry id."
  end

  @impl true
  def execute(params, frame) do
    case Mcp.Food.get_entry(s(params)["id"]) do
      {:ok, entry} -> json(entry, frame)
      {:error, msg} -> err(msg, frame)
    end
  end
end

defmodule Mcp.Tools.FoodGetGoals do
  @moduledoc "The currently active daily nutrition goals (latest effective_from)."
  use Anubis.Server.Component, type: :tool, scopes: ["food:read"]
  use Mcp.Tool
  import Mcp.Food.ToolUtil
  @impl Mcp.Tool
  def name, do: "food.get_goals"
  @impl Mcp.Tool
  def scopes, do: ["food:read"]

  schema do
  end

  @impl true
  def execute(_params, frame) do
    case Mcp.Food.goals() do
      nil -> json(%{"goals" => nil, "message" => "No goals set."}, frame)
      goals -> json(goals, frame)
    end
  end
end

defmodule Mcp.Tools.FoodGetWeightHistory do
  @moduledoc "Recent weight measurements (manual / withings / whoop), newest first."
  use Anubis.Server.Component, type: :tool, scopes: ["food:read"]
  use Mcp.Tool
  import Mcp.Food.ToolUtil
  @impl Mcp.Tool
  def name, do: "food.get_weight_history"
  @impl Mcp.Tool
  def scopes, do: ["food:read"]

  schema do
    field :limit, :integer,
      required: false,
      description: "Max measurements (default 30, max 366; a leap-year window is 366 days)."
  end

  @impl true
  def execute(params, frame) do
    opts =
      case s(params)["limit"] do
        nil -> %{}
        l -> %{limit: l}
      end

    json(%{"measurements" => Mcp.Food.weight_history(opts)}, frame)
  end
end

defmodule Mcp.Tools.FoodGetUserProfile do
  @moduledoc "The user profile used for goal calculations (height, DOB, sex, activity level)."
  use Anubis.Server.Component, type: :tool, scopes: ["food:read"]
  use Mcp.Tool
  import Mcp.Food.ToolUtil
  @impl Mcp.Tool
  def name, do: "food.get_user_profile"
  @impl Mcp.Tool
  def scopes, do: ["food:read"]

  schema do
  end

  @impl true
  def execute(_params, frame) do
    case Mcp.Food.user_profile() do
      nil -> json(%{"profile" => nil, "message" => "No profile set."}, frame)
      profile -> json(profile, frame)
    end
  end
end

# ── write tools (food:write — routine personal logging, not approval-gated) ──

defmodule Mcp.Tools.FoodLogWeight do
  @moduledoc "Log a manual weight measurement (writes source=manual). At most one manual entry per local date — a second same-day call is rejected (delete the existing one first to re-log)."
  use Anubis.Server.Component, type: :tool, scopes: ["food:write"]
  use Mcp.Tool
  import Mcp.Food.ToolUtil
  @impl Mcp.Tool
  def name, do: "food.log_weight"
  @impl Mcp.Tool
  def scopes, do: ["food:write"]

  schema do
    field :weight_kg, {:either, {:float, :integer}},
      required: true,
      description: "Body weight in kg."

    field :body_fat_pct, {:either, {:float, :integer}},
      required: false,
      description: "Body-fat percentage (0-100)."

    field :notes, :string, required: false, description: "Optional note."
  end

  @impl true
  def execute(params, frame) do
    p = s(params)
    opts = %{body_fat_pct: p["body_fat_pct"], notes: p["notes"]}

    case Mcp.Food.log_weight(p["weight_kg"], opts) do
      {:ok, res} -> json(res, frame)
      {:error, msg} -> err(msg, frame)
    end
  end
end

defmodule Mcp.Tools.FoodLogWater do
  @moduledoc "Log water intake in milliliters (no macros). Returns the updated day summary."
  use Anubis.Server.Component, type: :tool, scopes: ["food:write"]
  use Mcp.Tool
  import Mcp.Food.ToolUtil
  @impl Mcp.Tool
  def name, do: "food.log_water"
  @impl Mcp.Tool
  def scopes, do: ["food:write"]

  schema do
    field :ml, {:either, {:float, :integer}}, required: true, description: "Milliliters of water."

    field :client_request_id, :string,
      required: false,
      description:
        "Idempotency key — a repeat call returns the existing entry instead of logging again."
  end

  @impl true
  def execute(params, frame) do
    p = s(params)
    {:ok, res} = Mcp.Food.log_water(p["ml"], %{client_request_id: p["client_request_id"]})
    json(res, frame)
  end
end

defmodule Mcp.Tools.FoodSetGoals do
  @moduledoc "Set/version daily nutrition goals. Never updates in place; effective_from defaults to today."
  use Anubis.Server.Component, type: :tool, scopes: ["food:write"]
  use Mcp.Tool
  import Mcp.Food.ToolUtil
  @impl Mcp.Tool
  def name, do: "food.set_goals"
  @impl Mcp.Tool
  def scopes, do: ["food:write"]

  schema do
    field :daily_kcal, {:either, {:float, :integer}},
      required: true,
      description: "Daily calorie target."

    field :daily_protein_g, {:either, {:float, :integer}},
      required: true,
      description: "Daily protein (g)."

    field :daily_carbs_g, {:either, {:float, :integer}},
      required: true,
      description: "Daily carbs (g)."

    field :daily_fat_g, {:either, {:float, :integer}},
      required: true,
      description: "Daily fat (g)."

    field :daily_sugar_g, {:either, {:float, :integer}},
      required: false,
      description: "Daily sugar ceiling (g)."

    field :daily_fiber_g, {:either, {:float, :integer}},
      required: false,
      description: "Daily fiber target (g)."

    field :daily_water_ml, {:either, {:float, :integer}},
      required: false,
      description: "Daily water target (ml)."

    field :daily_caffeine_mg, {:either, {:float, :integer}},
      required: false,
      description: "Daily caffeine ceiling (mg)."

    field :weight_kg, {:either, {:float, :integer}},
      required: false,
      description: "Reference weight at goal-setting."

    field :effective_from, :string, required: false, description: "YYYY-MM-DD; defaults to today."
    field :notes, :string, required: false, description: "Optional note."
  end

  @impl true
  def execute(params, frame) do
    {:ok, res} = Mcp.Food.set_goals(s(params))
    json(res, frame)
  end
end

defmodule Mcp.Tools.FoodLogFood do
  @moduledoc "Log a food entry from text and/or a photo. This tool NEVER analyses inline: it returns in well under a second and never blocks your request. The receipt carries `accepted: true`, a permanent `entry_id`, your `client_request_id` echoed back, and `analysis.state` (`queued`, `running`, `retrying`, `complete`, or `failed`). A `queued`/`running`/`retrying` receipt means the meal IS logged and is being analysed — treat it as success, never as an error and never as a reason to retry. A background worker resolves items and macros onto the same entry; you are woken when analysis reaches a terminal state, and `food_get_entry` with the returned `entry_id` fetches the latest result at any time. Retrying with the SAME `client_request_id` is always safe and returns the existing entry without paying for another analysis; use a distinct id only when you intentionally want a second entry. For automation photo uploads, prefer the direct POST /food-photo intake. For MCP callers, use image_url or small image_base64 + image_mime."
  use Anubis.Server.Component, type: :tool, scopes: ["food:write"]
  use Mcp.Tool
  import Mcp.Food.ToolUtil
  @impl Mcp.Tool
  def name, do: "food.log_food"
  @impl Mcp.Tool
  def scopes, do: ["food:write"]

  schema do
    field :description, :string,
      required: false,
      description:
        "Free-text description of the meal, e.g. 'spaghetti alle vongole and a glass of white wine'. Optional when an image is given."

    field :image_url, :string,
      required: false,
      description:
        "Public http(s) URL to a food photo (server-fetched, SSRF-guarded). Use when you have a hosted URL."

    field :image_base64, :string,
      required: false,
      description:
        "Base64-encoded image bytes (small images only — large b64 is truncated by tool-arg limits; prefer image_url)."

    field :image_mime, :string,
      required: false,
      description: "MIME type for image_base64 (e.g. image/jpeg). Required with image_base64."

    field :meal_type, :string, required: false, description: "breakfast|lunch|dinner|snack."
    field :eaten_at, :integer, required: false, description: "Unix-milliseconds; defaults to now."
    field :notes, :string, required: false, description: "Optional note."

    field :client_request_id, :string,
      required: false,
      description:
        "Stable idempotency key — always send one. Retrying with the SAME value returns the existing entry instead of logging the meal twice."

    field :minimal_response, :boolean,
      required: false,
      description: "Return a compact confirmation instead of the full entry+items payload."
  end

  @impl true
  def execute(params, frame) do
    case Mcp.Food.log_food(s(params)) do
      {:ok, res} -> json(res, frame)
      {:error, msg} -> err(msg, frame)
    end
  end
end

defmodule Mcp.Tools.FoodLogBarcode do
  @moduledoc "Log a food entry from a product barcode (Open Food Facts, USDA Branded fallback) with an optional portion. Response includes daily_totals."
  use Anubis.Server.Component, type: :tool, scopes: ["food:write"]
  use Mcp.Tool
  import Mcp.Food.ToolUtil
  @impl Mcp.Tool
  def name, do: "food.log_barcode"
  @impl Mcp.Tool
  def scopes, do: ["food:write"]

  schema do
    field :barcode, :string, required: true, description: "Product barcode (EAN/UPC/GTIN)."

    field :grams_consumed, Mcp.Food.NutrientBounds.portion_peri_type(),
      required: false,
      description: "Grams consumed (sets the portion at high confidence)."

    field :portion_desc, :string,
      required: false,
      description: "Natural-language portion, e.g. '1 can'."

    field :meal_type, :string, required: false, description: "breakfast|lunch|dinner|snack."
    field :eaten_at, :integer, required: false, description: "Unix-milliseconds; defaults to now."

    field :client_request_id, :string,
      required: false,
      description:
        "Idempotency key — a repeat call returns the original entry instead of logging again."
  end

  @impl true
  def execute(params, frame) do
    case Mcp.Food.log_barcode(s(params)) do
      {:ok, res} -> json(res, frame)
      {:error, msg} -> err(msg, frame)
    end
  end
end

defmodule Mcp.Tools.FoodLookupFood do
  @moduledoc "Preview the analysis pipeline (LLM identification + OFF/USDA/CIQUAL lookup) for a text description and/or a food photo, without storing an entry. Returns identified items with per-100g + consumed nutrition and a status (analyzed/needs_review/...)."
  use Anubis.Server.Component, type: :tool, scopes: ["food:read"]
  use Mcp.Tool
  import Mcp.Food.ToolUtil
  @impl Mcp.Tool
  def name, do: "food.lookup_food"
  @impl Mcp.Tool
  def scopes, do: ["food:read"]

  schema do
    field :description, :string,
      required: false,
      description:
        "Free-text food description, e.g. 'a bowl of oatmeal with banana and honey'. Optional when an image is given."

    field :image_url, :string,
      required: false,
      description: "Public http(s) URL to a food photo (server-fetched, SSRF-guarded)."

    field :image_base64, :string,
      required: false,
      description:
        "Base64-encoded image bytes (small images only — large b64 is truncated by tool-arg limits; prefer image_url)."

    field :image_mime, :string,
      required: false,
      description: "MIME type for image_base64 (e.g. image/jpeg). Required with image_base64."
  end

  @impl true
  def execute(params, frame) do
    case Mcp.Food.lookup_food(s(params)) do
      {:ok, res} -> json(res, frame)
      {:error, msg} -> err(msg, frame)
    end
  end
end

defmodule Mcp.Tools.FoodLookupBarcode do
  @moduledoc "Preview a barcode lookup (Open Food Facts, USDA Branded fallback) without storing an entry. Returns the matched product's per-100g nutrition."
  use Anubis.Server.Component, type: :tool, scopes: ["food:read"]
  use Mcp.Tool
  import Mcp.Food.ToolUtil
  @impl Mcp.Tool
  def name, do: "food.lookup_barcode"
  @impl Mcp.Tool
  def scopes, do: ["food:read"]

  schema do
    field :barcode, :string, required: true, description: "Product barcode (EAN/UPC/GTIN)."
  end

  @impl true
  def execute(params, frame) do
    json(Mcp.Food.Pipeline.barcode_pipeline(s(params)["barcode"]), frame)
  end
end

defmodule Mcp.Tools.FoodSetUserProfile do
  @moduledoc "Set/update the user profile used for goal calculations. Single-row upsert; omitted fields keep their value."
  use Anubis.Server.Component, type: :tool, scopes: ["food:write"]
  use Mcp.Tool
  import Mcp.Food.ToolUtil
  @impl Mcp.Tool
  def name, do: "food.set_user_profile"
  @impl Mcp.Tool
  def scopes, do: ["food:write"]

  schema do
    field :height_cm, {:either, {:float, :integer}}, required: false, description: "Height in cm."
    field :date_of_birth, :string, required: false, description: "YYYY-MM-DD."
    field :sex, :string, required: false, description: "male|female."

    field :activity_level, :string,
      required: false,
      description: "sedentary|light|moderate|active|very_active."

    field :notes, :string, required: false, description: "Optional note."
  end

  @impl true
  def execute(params, frame) do
    {:ok, res} = Mcp.Food.set_user_profile(s(params))
    json(res, frame)
  end
end

# ── review / correction tools (food:write) ──────────────────────────────────

defmodule Mcp.Tools.FoodGetNeedsReview do
  @moduledoc "List entries flagged for review (status needs_review/partial/unanalyzed/failed), newest first."
  use Anubis.Server.Component, type: :tool, scopes: ["food:read"]
  use Mcp.Tool
  import Mcp.Food.ToolUtil
  @impl Mcp.Tool
  def name, do: "food.get_needs_review"
  @impl Mcp.Tool
  def scopes, do: ["food:read"]

  schema do
    field :limit, :integer, required: false, description: "Max entries (default 50, max 200)."
  end

  @impl true
  def execute(params, frame) do
    json(%{"entries" => Mcp.Food.get_needs_review(s(params)["limit"] || 50)}, frame)
  end
end

defmodule Mcp.Tools.FoodUpdateEntry do
  @moduledoc "Update entry-level fields (meal_type, eaten_at, notes, status). Editing eaten_at re-derives local_date."
  use Anubis.Server.Component, type: :tool, scopes: ["food:write"]
  use Mcp.Tool
  import Mcp.Food.ToolUtil
  @impl Mcp.Tool
  def name, do: "food.update_entry"
  @impl Mcp.Tool
  def scopes, do: ["food:write"]

  schema do
    field :id, :integer, required: true, description: "Entry id."
    field :meal_type, :string, required: false, description: "breakfast|lunch|dinner|snack."
    field :eaten_at, :integer, required: false, description: "Unix-milliseconds."
    field :notes, :string, required: false, description: "Free-text note."

    field :status, :string,
      required: false,
      description: "analyzed|needs_review|partial|unanalyzed|failed."
  end

  @impl true
  def execute(params, frame) do
    case Mcp.Food.Edit.update_entry(s(params)) do
      {:ok, res} -> json(res, frame)
      {:error, msg} -> err(msg, frame)
    end
  end
end

defmodule Mcp.Tools.FoodDeleteEntry do
  @moduledoc "Delete an entry and all its items (and its stored photo). Destructive — confirm with the user first."
  use Anubis.Server.Component, type: :tool, scopes: ["food:write"]
  use Mcp.Tool
  import Mcp.Food.ToolUtil
  @impl Mcp.Tool
  def name, do: "food.delete_entry"
  @impl Mcp.Tool
  def scopes, do: ["food:write"]

  schema do
    field :id, :integer, required: true, description: "Entry id."
  end

  @impl true
  def execute(params, frame) do
    {:ok, res} = Mcp.Food.Edit.delete_entry(s(params)["id"])
    json(res, frame)
  end
end

defmodule Mcp.Tools.FoodUpdateItem do
  @moduledoc "Update item fields. Explicit edits survive non-forced reanalysis. A food label or gram amount becomes owner-authoritative for that field; setting a nutrient records that field as manual. An unconfirmed nutrient vector remains review-required and is not learned as food memory while populated estimated fields remain; use food.confirm_item to accept the whole vector. A portion-only edit auto-rescales derived macros. Completing the last outstanding item review moves a needs-review entry to analyzed, while partial/failed states remain unchanged."
  use Anubis.Server.Component, type: :tool, scopes: ["food:write"]
  use Mcp.Tool
  import Mcp.Food.ToolUtil
  @impl Mcp.Tool
  def name, do: "food.update_item"
  @impl Mcp.Tool
  def scopes, do: ["food:write"]

  schema do
    field :id, :integer, required: true, description: "Item id."
    field :food_label, :string, required: false, description: "Item label."

    field :portion_g, Mcp.Food.NutrientBounds.portion_peri_type(),
      required: false,
      description: "Portion in grams (rescales macros)."

    field :portion_desc, :string, required: false, description: "Natural-language portion."

    field :kcal, Mcp.Food.NutrientBounds.consumed_peri_type("kcal"),
      required: false,
      description: "Consumed kcal (manual override)."

    field :protein_g, Mcp.Food.NutrientBounds.consumed_peri_type("protein_g"),
      required: false,
      description: "Consumed protein (g)."

    field :carbs_g, Mcp.Food.NutrientBounds.consumed_peri_type("carbs_g"),
      required: false,
      description: "Consumed carbs (g)."

    field :fat_g, Mcp.Food.NutrientBounds.consumed_peri_type("fat_g"),
      required: false,
      description: "Consumed fat (g)."

    field :sugar_g, Mcp.Food.NutrientBounds.consumed_peri_type("sugar_g"),
      required: false,
      description: "Consumed sugar (g)."

    field :fiber_g, Mcp.Food.NutrientBounds.consumed_peri_type("fiber_g"),
      required: false,
      description: "Consumed fiber (g)."

    field :sodium_mg, Mcp.Food.NutrientBounds.consumed_peri_type("sodium_mg"),
      required: false,
      description: "Consumed sodium (mg)."

    field :water_ml, Mcp.Food.NutrientBounds.consumed_peri_type("water_ml"),
      required: false,
      description: "Water (ml)."

    field :caffeine_mg, Mcp.Food.NutrientBounds.consumed_peri_type("caffeine_mg"),
      required: false,
      description: "Caffeine (mg)."

    field :alcohol_g, Mcp.Food.NutrientBounds.consumed_peri_type("alcohol_g"),
      required: false,
      description: "Alcohol (g)."

    field :notes, :string, required: false, description: "Item note."
  end

  @impl true
  def execute(params, frame) do
    case Mcp.Food.Edit.update_item(s(params)) do
      {:ok, res} -> json(res, frame)
      {:error, msg} -> err(msg, frame)
    end
  end
end

defmodule Mcp.Tools.FoodDeleteItem do
  @moduledoc "Delete a line item; if its entry becomes empty, the entry is deleted too. Destructive — confirm with the user first."
  use Anubis.Server.Component, type: :tool, scopes: ["food:write"]
  use Mcp.Tool
  import Mcp.Food.ToolUtil
  @impl Mcp.Tool
  def name, do: "food.delete_item"
  @impl Mcp.Tool
  def scopes, do: ["food:write"]

  schema do
    field :id, :integer, required: true, description: "Item id."
  end

  @impl true
  def execute(params, frame) do
    case Mcp.Food.Edit.delete_item(s(params)["id"]) do
      {:ok, res} -> json(res, frame)
      {:error, msg} -> err(msg, frame)
    end
  end
end

defmodule Mcp.Tools.FoodConfirmItem do
  @moduledoc "Mark an item's macros as user-confirmed: pins them manual so the verifier/reanalyze won't re-correct them, remembers the label->macros mapping so the same food is priced directly next time, and completes the parent needs-review state when no other item still requires review."
  use Anubis.Server.Component, type: :tool, scopes: ["food:write"]
  use Mcp.Tool
  import Mcp.Food.ToolUtil
  @impl Mcp.Tool
  def name, do: "food.confirm_item"
  @impl Mcp.Tool
  def scopes, do: ["food:write"]

  schema do
    field :id, :integer, required: true, description: "Item id."
  end

  @impl true
  def execute(params, frame) do
    case Mcp.Food.Edit.confirm_item(s(params)["id"]) do
      {:ok, res} -> json(res, frame)
      {:error, msg} -> err(msg, frame)
    end
  end
end

defmodule Mcp.Tools.FoodReanalyzeEntry do
  @moduledoc "Re-run the analysis pipeline on an existing entry (barcode/text/photo). Preserves manually-edited items unless force=true. Useful after a transient OpenRouter/OFF/USDA failure."
  use Anubis.Server.Component, type: :tool, scopes: ["food:write"]
  use Mcp.Tool
  import Mcp.Food.ToolUtil
  @impl Mcp.Tool
  def name, do: "food.reanalyze_entry"
  @impl Mcp.Tool
  def scopes, do: ["food:write"]

  schema do
    field :id, :integer, required: true, description: "Entry id."

    field :force, :boolean,
      required: false,
      description: "Also re-price manually-edited items (default false)."
  end

  @impl true
  def execute(params, frame) do
    p = s(params)

    case Mcp.Food.Edit.reanalyze_entry(p["id"], p["force"] || false) do
      {:ok, res} -> json(res, frame)
      {:error, msg} -> err(msg, frame)
    end
  end
end

# ── analytics + goal-proposal tools (food:read) ─────────────────────────────

defmodule Mcp.Tools.FoodQueryHistory do
  @moduledoc "Time-series aggregate of a metric over a window, optionally grouped by day/week/month. For current-caffeine-in-system questions use analyze_caffeine instead."
  use Anubis.Server.Component, type: :tool, scopes: ["food:read"]
  use Mcp.Tool
  import Mcp.Food.ToolUtil
  @impl Mcp.Tool
  def name, do: "food.query_history"
  @impl Mcp.Tool
  def scopes, do: ["food:read"]

  schema do
    field :metric, :string,
      required: true,
      description:
        "kcal|protein_g|carbs_g|fat_g|fiber_g|water_ml|caffeine_mg|alcohol_g|kcal_vs_goal."

    field :agg, :string,
      required: true,
      description: "sum|avg|min|max (applied within week/month buckets)."

    field :window, :string,
      required: false,
      description:
        "Preset window: 7d|14d|30d|90d|mtd|ytd (default 7d). Ignored if start+end given."

    field :start, :string,
      required: false,
      description: "Custom range start YYYY-MM-DD (with end)."

    field :end, :string, required: false, description: "Custom range end YYYY-MM-DD (with start)."
    field :group_by, :string, required: false, description: "day|week|month (default day)."
  end

  @impl true
  def execute(params, frame) do
    p = s(params)

    json(
      Mcp.Food.Analytics.query_history(
        p["metric"],
        p["agg"],
        window_arg(p),
        p["group_by"] || "day"
      ),
      frame
    )
  end
end

defmodule Mcp.Tools.FoodGetAdherenceSummary do
  @moduledoc "Goal adherence + logging consistency over a window: per-metric average goal, average consumed, % of goal, days under/over/within-10%, plus logging streak + coverage. Prefer this over multiple query_history calls."
  use Anubis.Server.Component, type: :tool, scopes: ["food:read"]
  use Mcp.Tool
  import Mcp.Food.ToolUtil
  @impl Mcp.Tool
  def name, do: "food.get_adherence_summary"
  @impl Mcp.Tool
  def scopes, do: ["food:read"]

  schema do
    field :window, :string,
      required: false,
      description:
        "Preset window: 7d|14d|30d|90d|mtd|ytd (default 7d). Ignored if start+end given."

    field :start, :string,
      required: false,
      description: "Custom range start YYYY-MM-DD (with end)."

    field :end, :string, required: false, description: "Custom range end YYYY-MM-DD (with start)."

    field :metrics, {:list, :string},
      required: false,
      description:
        "Subset of kcal|protein_g|carbs_g|fat_g|fiber_g|water_ml|caffeine_mg (default kcal,protein_g,carbs_g,fat_g)."
  end

  @impl true
  def execute(params, frame) do
    p = s(params)
    json(Mcp.Food.Analytics.get_adherence_summary(window_arg(p), p["metrics"]), frame)
  end
end

defmodule Mcp.Tools.FoodComputeTargetGoals do
  @moduledoc "Propose daily kcal + macro targets via Mifflin-St Jeor BMR x activity - deficit. Returns a PROPOSAL only (does not store); review then call set_goals. Defaults height/age/sex/activity from the user profile and weight from the latest weight_log."
  use Anubis.Server.Component, type: :tool, scopes: ["food:read"]
  use Mcp.Tool
  import Mcp.Food.ToolUtil
  @impl Mcp.Tool
  def name, do: "food.compute_target_goals"
  @impl Mcp.Tool
  def scopes, do: ["food:read"]

  schema do
    field :weight_kg, {:either, {:float, :integer}},
      required: false,
      description: "Current weight; defaults to the latest weight_log row."

    field :height_cm, {:either, {:float, :integer}},
      required: false,
      description: "Overrides the user profile."

    field :age_years, {:either, {:float, :integer}},
      required: false,
      description: "Overrides the date-of-birth calculation."

    field :sex, :string, required: false, description: "male|female (overrides profile)."

    field :activity_level, :string,
      required: false,
      description: "sedentary|light|moderate|active|very_active (overrides profile)."

    field :weekly_loss_kg, {:either, {:float, :integer}},
      required: false,
      description: "Positive for fat loss, negative for gain, 0 for maintenance."

    field :target_weight_kg, {:either, {:float, :integer}},
      required: false,
      description: "Target weight (for weeks-to-target / derived loss rate)."

    field :target_date, :string,
      required: false,
      description: "YYYY-MM-DD; with target_weight_kg derives weekly_loss_kg."

    field :protein_g_per_kg, {:either, {:float, :integer}},
      required: false,
      description: "Defaults to 2.0 when losing, 1.8 otherwise."

    field :fat_pct_of_kcal, {:either, {:float, :integer}},
      required: false,
      description: "Fraction in [0,1]; defaults to 0.25. Pass 0.25 not 25."
  end

  @impl true
  def execute(params, frame) do
    case Mcp.Food.Analytics.compute_target_goals(s(params)) do
      {:ok, res} -> json(res, frame)
      {:error, msg} -> err(msg, frame)
    end
  end
end

defmodule Mcp.Tools.FoodRecalibrateGoals do
  @moduledoc "Estimate the user's ACTUAL TDEE from logged intake + observed weight change, then propose targets for a stated weekly_loss_kg. More accurate than formula-only after 2-4 weeks of logging. Returns a PROPOSAL only."
  use Anubis.Server.Component, type: :tool, scopes: ["food:read"]
  use Mcp.Tool
  import Mcp.Food.ToolUtil
  @impl Mcp.Tool
  def name, do: "food.recalibrate_goals_from_history"
  @impl Mcp.Tool
  def scopes, do: ["food:read"]

  schema do
    field :weekly_loss_kg, {:either, {:float, :integer}},
      required: true,
      description: "Desired weekly loss for the new goal."

    field :window_days, :integer, required: false, description: "Lookback window (default 28)."

    field :target_weight_kg, {:either, {:float, :integer}},
      required: false,
      description: "Target weight (for weeks-to-target)."

    field :protein_g_per_kg, {:either, {:float, :integer}},
      required: false,
      description: "Defaults to 2.0 when losing, 1.8 otherwise."

    field :fat_pct_of_kcal, {:either, {:float, :integer}},
      required: false,
      description: "Fraction in [0,1]; defaults to 0.25. Pass 0.25 not 25."

    field :sex, :string, required: false, description: "male|female (overrides profile)."
  end

  @impl true
  def execute(params, frame) do
    case Mcp.Food.Analytics.recalibrate_goals_from_history(s(params)) do
      {:ok, res} -> json(res, frame)
      {:error, msg} -> err(msg, frame)
    end
  end
end

defmodule Mcp.Tools.FoodAnalyzeCaffeine do
  @moduledoc "Estimate caffeine still in the system + decay curve, from recently logged entries (one-compartment monoexponential decay, default t-half 5h). Use this — not query_history — for 'how much caffeine do I have right now' / 'will I sleep if I drink coffee now' / 'when will I clear the threshold'."
  use Anubis.Server.Component, type: :tool, scopes: ["food:read"]
  use Mcp.Tool
  import Mcp.Food.ToolUtil
  @impl Mcp.Tool
  def name, do: "food.analyze_caffeine"
  @impl Mcp.Tool
  def scopes, do: ["food:read"]

  schema do
    field :at, :integer,
      required: false,
      description: "Unix-milliseconds point-in-time query (default now)."

    field :through, :integer,
      required: false,
      description:
        "Unix-milliseconds; if set, returns a 30-min-step series from `at` to `through`."

    field :bedtime, :string,
      required: false,
      description:
        "Bedtime as HH:MM (today in LOCAL_TZ, rolls to tomorrow if past) or a full ISO timestamp; returns bedtime_mg."

    field :half_life_hours, {:either, {:float, :integer}},
      required: false,
      description: "Elimination half-life (default 5.0, adult median EFSA 2015)."

    field :threshold_mg, {:either, {:float, :integer}},
      required: false,
      description: "Sleep-disruption / back-to-baseline threshold (default 100 mg)."

    field :lookback_hours, {:either, {:float, :integer}},
      required: false,
      description: "How far back to scan for doses (default 24)."
  end

  @impl true
  def execute(params, frame) do
    json(Mcp.Food.Analytics.analyze_caffeine(s(params)), frame)
  end
end

defmodule Mcp.Tools.FoodExportCsv do
  @moduledoc """
  Export entries, items, or daily totals as spreadsheet-safe CSV for a date
  range. Text cells beginning with a spreadsheet formula trigger are prefixed
  with a single quote; ordinary text and numeric values, including negative
  numbers, retain their CSV meaning.
  """
  use Anubis.Server.Component, type: :tool, scopes: ["food:read"]
  use Mcp.Tool
  import Mcp.Food.ToolUtil
  @impl Mcp.Tool
  def name, do: "food.export_csv"
  @impl Mcp.Tool
  def scopes, do: ["food:read"]

  schema do
    field :start_date, :string, required: true, description: "Range start YYYY-MM-DD (inclusive)."
    field :end_date, :string, required: true, description: "Range end YYYY-MM-DD (inclusive)."
    field :granularity, :string, required: true, description: "entries|items|daily_totals."
  end

  @impl true
  def execute(params, frame) do
    p = s(params)

    case Mcp.Food.Analytics.export_csv(p["start_date"], p["end_date"], p["granularity"]) do
      {:ok, res} -> json(res, frame)
      {:error, msg} -> err(msg, frame)
    end
  end
end
