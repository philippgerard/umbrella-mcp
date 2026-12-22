defmodule Mcp.Repos.Food.Migrations.CreateFood do
  use Ecto.Migration

  # Adopt-in-place (§6 data continuity): the FINAL cumulative schema of the live
  # predecessor food DB (init 0001 + ALTERs/rebuilds 0002-0013), all IF NOT EXISTS so
  # the live foodlog.db is used as-is when adopted; on a fresh DB this creates the
  # working schema. CIQUAL *data* loads separately (bundled CSV) — deferred; an
  # adopted DB already has it. Sodium is mg/100g everywhere (post-0007).
  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS food_entries (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      client_request_id TEXT UNIQUE,
      logged_at INTEGER NOT NULL,
      eaten_at INTEGER NOT NULL,
      local_date TEXT NOT NULL,
      input_modality TEXT NOT NULL CHECK (input_modality IN ('text','image','barcode','structured')),
      raw_input TEXT,
      image_local_path TEXT,
      image_key TEXT,
      image_storage TEXT CHECK (image_storage IN ('local','archived') OR image_storage IS NULL),
      image_archived_at INTEGER,
      image_mime TEXT,
      image_bytes INTEGER,
      image_sha256 TEXT,
      meal_type TEXT CHECK (meal_type IN ('breakfast','lunch','dinner','snack') OR meal_type IS NULL),
      status TEXT NOT NULL DEFAULT 'analyzed' CHECK (status IN ('analyzed','needs_review','partial','unanalyzed','failed')),
      status_reason TEXT,
      notes TEXT,
      total_kcal REAL, total_protein_g REAL, total_carbs_g REAL, total_fat_g REAL,
      total_sugar_g REAL, total_fiber_g REAL, total_sodium_mg REAL, total_water_ml REAL,
      total_caffeine_mg REAL, total_alcohol_g REAL
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_entries_date ON food_entries(local_date DESC)")
    execute("CREATE INDEX IF NOT EXISTS idx_entries_status_open ON food_entries(status) WHERE status != 'analyzed'")

    execute("""
    CREATE TABLE IF NOT EXISTS food_items (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      entry_id INTEGER NOT NULL REFERENCES food_entries(id) ON DELETE CASCADE,
      position INTEGER NOT NULL,
      food_label TEXT NOT NULL,
      identity_source TEXT NOT NULL CHECK (identity_source IN ('llm','barcode','manual','structured')),
      identity_confidence TEXT CHECK (identity_confidence IN ('low','medium','high') OR identity_confidence IS NULL),
      identity_kind TEXT CHECK (identity_kind IN ('branded','generic','homemade','liquid','other') OR identity_kind IS NULL),
      portion_source TEXT NOT NULL CHECK (portion_source IN ('llm','user','barcode','manual')),
      portion_confidence TEXT CHECK (portion_confidence IN ('low','medium','high') OR portion_confidence IS NULL),
      portion_g REAL,
      portion_desc TEXT,
      nutrition_source TEXT NOT NULL CHECK (nutrition_source IN ('off','usda','ciqual','llm','manual','label')),
      nutrition_source_ref TEXT,
      nutrition_data_type TEXT,
      nutrition_match_score REAL,
      nutrition_confidence TEXT CHECK (nutrition_confidence IN ('low','medium','high') OR nutrition_confidence IS NULL),
      kcal_per_100g REAL, protein_per_100g REAL, carbs_per_100g REAL, fat_per_100g REAL,
      sugar_per_100g REAL, fiber_per_100g REAL, sodium_per_100g REAL,
      caffeine_per_100g REAL, alcohol_per_100g REAL,
      kcal REAL, protein_g REAL, carbs_g REAL, fat_g REAL, sugar_g REAL, fiber_g REAL,
      sodium_mg REAL, water_ml REAL, caffeine_mg REAL, alcohol_g REAL,
      manual_overrides TEXT,
      notes TEXT,
      dish_role TEXT CHECK (dish_role IN ('starter','main','side','dessert','drink','snack','unknown') OR dish_role IS NULL),
      cuisine TEXT CHECK (cuisine IN ('italian','french','german','asian','american','mediterranean','other') OR cuisine IS NULL)
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_items_entry ON food_items(entry_id)")
    execute("CREATE INDEX IF NOT EXISTS idx_items_nutrition_source ON food_items(nutrition_source)")
    execute("CREATE INDEX IF NOT EXISTS idx_items_dish_role ON food_items(dish_role) WHERE dish_role IS NOT NULL")
    execute("CREATE INDEX IF NOT EXISTS idx_items_cuisine ON food_items(cuisine) WHERE cuisine IS NOT NULL")

    execute("""
    CREATE TABLE IF NOT EXISTS item_revisions (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      item_id INTEGER NOT NULL REFERENCES food_items(id) ON DELETE CASCADE,
      revised_at INTEGER NOT NULL,
      reason TEXT NOT NULL CHECK (reason IN ('reanalyze','manual_edit','correction')),
      prior_state TEXT NOT NULL
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_revisions_item ON item_revisions(item_id, revised_at DESC)")

    execute("""
    CREATE TABLE IF NOT EXISTS food_lookup_cache (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      cache_key TEXT NOT NULL UNIQUE,
      payload TEXT NOT NULL,
      fetched_at INTEGER NOT NULL,
      expires_at INTEGER NOT NULL
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_cache_expiry ON food_lookup_cache(expires_at)")

    execute("""
    CREATE TABLE IF NOT EXISTS goals (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      effective_from TEXT NOT NULL,
      daily_kcal REAL NOT NULL, daily_protein_g REAL NOT NULL, daily_carbs_g REAL NOT NULL, daily_fat_g REAL NOT NULL,
      daily_sugar_g REAL, daily_fiber_g REAL, daily_water_ml REAL,
      weight_kg REAL, target_deficit_kcal REAL, notes TEXT, created_at INTEGER NOT NULL,
      daily_caffeine_mg REAL
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_goals_effective ON goals(effective_from DESC)")

    execute("""
    CREATE TABLE IF NOT EXISTS weight_log (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      logged_at INTEGER NOT NULL,
      local_date TEXT NOT NULL,
      weight_kg REAL NOT NULL,
      body_fat_pct REAL,
      source TEXT NOT NULL CHECK (source IN ('manual','whoop','withings')),
      notes TEXT
    )
    """)

    execute("CREATE UNIQUE INDEX IF NOT EXISTS idx_weight_date_source ON weight_log(local_date, source)")

    execute("""
    CREATE TABLE IF NOT EXISTS ciqual_foods (
      alim_code INTEGER PRIMARY KEY,
      food_label TEXT NOT NULL,
      food_group TEXT, food_subgroup TEXT,
      kcal_per_100g REAL, protein_per_100g REAL, carbs_per_100g REAL, fat_per_100g REAL,
      sugar_per_100g REAL, fiber_per_100g REAL, sodium_per_100g REAL, water_per_100g REAL,
      ingested_at INTEGER NOT NULL,
      caffeine_per_100g REAL, alcohol_per_100g REAL
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_ciqual_label ON ciqual_foods(food_label)")
    execute("CREATE INDEX IF NOT EXISTS idx_ciqual_group ON ciqual_foods(food_group)")

    execute("""
    CREATE TABLE IF NOT EXISTS user_profile (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      height_cm REAL,
      date_of_birth TEXT,
      sex TEXT CHECK (sex IN ('male','female') OR sex IS NULL),
      activity_level TEXT CHECK (activity_level IN ('sedentary','light','moderate','active','very_active') OR activity_level IS NULL),
      notes TEXT,
      updated_at INTEGER NOT NULL
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS food_memory (
      normalized_label TEXT PRIMARY KEY,
      food_label TEXT NOT NULL,
      nutrition_source TEXT, nutrition_source_ref TEXT,
      kcal_per_100g REAL, protein_per_100g REAL, carbs_per_100g REAL, fat_per_100g REAL,
      sugar_per_100g REAL, fiber_per_100g REAL, sodium_per_100g REAL, caffeine_per_100g REAL,
      typical_portion_g REAL, typical_portion_desc TEXT,
      hit_count INTEGER NOT NULL DEFAULT 0,
      last_confirmed_at INTEGER NOT NULL, created_at INTEGER NOT NULL,
      alcohol_per_100g REAL
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS verify_verdicts (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      entry_id INTEGER, item_label TEXT, db_label TEXT, db_source TEXT,
      consistent INTEGER NOT NULL, corrected INTEGER NOT NULL,
      reason TEXT, model TEXT, created_at INTEGER NOT NULL
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_verify_verdicts_created ON verify_verdicts (created_at)")
  end

  def down do
    for t <- ~w(verify_verdicts food_memory user_profile ciqual_foods weight_log goals
                food_lookup_cache item_revisions food_items food_entries) do
      execute("DROP TABLE IF EXISTS #{t}")
    end
  end
end
