defmodule Mcp.Food.Entry do
  @moduledoc "A logged food entry (the per-entry macro rollups live here)."
  use Ecto.Schema

  schema "food_entries" do
    field :client_request_id, :string
    field :logged_at, :integer
    field :eaten_at, :integer
    field :local_date, :string
    field :input_modality, :string
    field :raw_input, :string
    field :image_storage, :string
    field :image_key, :string
    field :image_local_path, :string
    field :image_mime, :string
    field :image_bytes, :integer
    field :image_sha256, :string
    field :meal_type, :string
    field :status, :string
    field :status_reason, :string
    field :notes, :string
    field :total_kcal, :float
    field :total_protein_g, :float
    field :total_carbs_g, :float
    field :total_fat_g, :float
    field :total_sugar_g, :float
    field :total_fiber_g, :float
    field :total_sodium_mg, :float
    field :total_water_ml, :float
    field :total_caffeine_mg, :float
    field :total_alcohol_g, :float
  end
end

defmodule Mcp.Food.Item do
  @moduledoc "A line item within a food entry."
  use Ecto.Schema

  schema "food_items" do
    field :entry_id, :integer
    field :position, :integer
    field :food_label, :string
    field :identity_source, :string
    field :identity_kind, :string
    field :portion_source, :string
    field :portion_g, :float
    field :portion_desc, :string
    field :nutrition_source, :string
    field :kcal, :float
    field :protein_g, :float
    field :carbs_g, :float
    field :fat_g, :float
    field :sugar_g, :float
    field :fiber_g, :float
    field :sodium_mg, :float
    field :water_ml, :float
    field :water_per_100g, :float
    field :caffeine_mg, :float
    field :alcohol_g, :float
    field :stated_nutrient_provenance, :string
    field :dish_role, :string
    field :cuisine, :string
    field :notes, :string
  end
end

defmodule Mcp.Food.Goal do
  @moduledoc "A dated daily-goals row (latest effective_from wins)."
  use Ecto.Schema

  schema "goals" do
    field :effective_from, :string
    field :daily_kcal, :float
    field :daily_protein_g, :float
    field :daily_carbs_g, :float
    field :daily_fat_g, :float
    field :daily_sugar_g, :float
    field :daily_fiber_g, :float
    field :daily_water_ml, :float
    field :daily_caffeine_mg, :float
    field :weight_kg, :float
    field :target_deficit_kcal, :float
    field :notes, :string
    field :created_at, :integer
  end
end

defmodule Mcp.Food.Weight do
  @moduledoc "A weight measurement (manual / whoop / withings)."
  use Ecto.Schema

  schema "weight_log" do
    field :logged_at, :integer
    field :local_date, :string
    field :weight_kg, :float
    field :body_fat_pct, :float
    field :source, :string
    field :notes, :string
  end
end

defmodule Mcp.Food.Profile do
  @moduledoc "The single-row user profile (id = 1)."
  use Ecto.Schema

  schema "user_profile" do
    field :height_cm, :float
    field :date_of_birth, :string
    field :sex, :string
    field :activity_level, :string
    field :notes, :string
    field :updated_at, :integer
  end
end
