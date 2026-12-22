defmodule Mcp.Food.Caffeine do
  @moduledoc """
  Direct caffeine lookup table (ported from the earlier TypeScript server's `caffeine.ts`). Patches
  `caffeine_per_100g` onto a resolved item when the chosen DB source (OFF/USDA/
  CIQUAL) carried none — critical for CIQUAL (the bundled 2020 EN table has no
  caffeine column, so every espresso routed through the European path would log as
  zero). Values are mg/100g of the *prepared* beverage as commonly consumed
  (population averages; cross-referenced from USDA FDC, EFSA 2015, retail surveys).

  Rule order matters: decaf first (gates all coffee/tea), then most-specific
  preparations before generic fallbacks. First matching pattern wins.
  """

  # {patterns, mg_per_100g, canonical}
  @rules [
    # Decaf gates everything
    {[~r/\bdecaf\b/i, ~r/\bdecaffeinated\b/i, ~r/\bcaffeine[- ]free\b/i], 2, "decaf"},

    # Espresso family (concentrated ~30ml shots)
    {[~r/\bristretto\b/i], 270, "ristretto"},
    {[~r/\bespresso\b/i, ~r/\bdoppio\b/i, ~r/\bcaff[eè]\s+solo\b/i, ~r/\bshot of coffee\b/i], 212,
     "espresso"},
    {[~r/\bespresso macchiato\b/i, ~r/\bcaff[eè] macchiato\b/i], 150, "espresso macchiato"},
    {[~r/\bcortado\b/i, ~r/\bgibraltar\b/i], 130, "cortado"},
    {[
       ~r/\bmoka pot\b/i,
       ~r/\bmoka coffee\b/i,
       ~r/\bbialetti\b/i,
       ~r/\bcaffettiera\b/i,
       ~r/\bstovetop coffee\b/i
     ], 115, "moka pot coffee"},

    # Espresso + milk drinks
    {[~r/\bflat white\b/i], 70, "flat white"},
    {[~r/\bcappuccino\b/i], 55, "cappuccino"},
    {[~r/\blatte macchiato\b/i], 30, "latte macchiato"},
    {[
       ~r/\bcaff[eè] latte\b/i,
       ~r/\bcaffe latte\b/i,
       ~r/\bcafé latte\b/i,
       ~r/\bcafe latte\b/i,
       ~r/\b(?<!matcha )(?<!chai )latte\b/i
     ], 35, "caffè latte"},
    {[~r/\bmocha\b/i, ~r/\bmochaccino\b/i, ~r/\bmocaccino\b/i], 30, "mocha"},

    # Brewed / filter / cold
    {[~r/\bnitro( cold)? brew\b/i, ~r/\bnitro coffee\b/i], 80, "nitro cold brew"},
    {[~r/\bcold brew\b/i], 60, "cold brew coffee"},
    {[~r/\bfrench press\b/i, ~r/\bcafeti[èe]re\b/i], 50, "french press coffee"},
    {[~r/\bamericano\b/i, ~r/\bcaff[eè] americano\b/i, ~r/\blungo\b/i], 40, "americano"},
    {[
       ~r/\b(drip|filter|brewed|pour[- ]over|chemex|v60|aeropress) coffee\b/i,
       ~r/\bbrewed coffee\b/i,
       ~r/\bblack coffee\b/i,
       ~r/\biced coffee\b/i,
       ~r/\bdrip\b/i
     ], 40, "brewed coffee"},
    {[~r/\binstant coffee\b/i, ~r/\bnescaf[eé]\b/i, ~r/\bdalgona\b/i], 32, "instant coffee"},
    # Generic coffee — defaults to brewed; sits last in the coffee tier.
    {[~r/\bcoffee\b/i, ~r/\bkaffee\b/i, ~r/\bcaf[eé]\b/i], 40, "coffee (assumed brewed)"},

    # Matcha
    {[~r/\bmatcha latte\b/i], 25, "matcha latte"},
    {[~r/\busucha\b/i, ~r/\bceremonial matcha\b/i, ~r/\bmatcha tea\b/i], 85, "ceremonial matcha"},
    {[~r/\bmatcha\b/i], 40, "matcha (whisked)"},

    # Tea
    {[~r/\byerba mate\b/i, ~r/\bmate tea\b/i], 30, "yerba mate"},
    {[~r/\bchai latte\b/i, ~r/\bmasala chai\b/i], 25, "chai latte"},
    {[
       ~r/\bblack tea\b/i,
       ~r/\bearl grey\b/i,
       ~r/\benglish breakfast\b/i,
       ~r/\birish breakfast\b/i,
       ~r/\bassam\b/i,
       ~r/\bdarjeeling\b/i,
       ~r/\bceylon\b/i,
       ~r/\blapsang\b/i
     ], 20, "black tea"},
    {[~r/\boolong\b/i, ~r/\bwulong\b/i], 16, "oolong tea"},
    {[
       ~r/\bgreen tea\b/i,
       ~r/\bsencha\b/i,
       ~r/\bgyokuro\b/i,
       ~r/\bgenmaicha\b/i,
       ~r/\bhojicha\b/i,
       ~r/\bbancha\b/i
     ], 12, "green tea"},
    {[~r/\bwhite tea\b/i, ~r/\bsilver needle\b/i], 6, "white tea"},

    # Caffeine-free teas (explicit zeros so they don't fall through to "tea")
    {[
       ~r/\brooibos\b/i,
       ~r/\bherbal tea\b/i,
       ~r/\bchamomile\b/i,
       ~r/\bcamomile\b/i,
       ~r/\bpeppermint tea\b/i,
       ~r/\bmint tea\b/i,
       ~r/\bginger tea\b/i,
       ~r/\bfruit tea\b/i,
       ~r/\brosehip\b/i,
       ~r/\bhibiscus\b/i,
       ~r/\bverveine\b/i,
       ~r/\bverbena\b/i,
       ~r/\blemon balm\b/i,
       ~r/\btisane\b/i
     ], 0, "herbal/caffeine-free tea"},

    # Generic tea — defaults to black; sits last in the tea tier.
    {[~r/\btea\b/i, ~r/\btee\b/i], 20, "tea (assumed black)"},

    # Energy drinks (mg per 100ml of the as-sold beverage)
    {[~r/\bred bull\b/i], 32, "Red Bull"},
    {[~r/\bmonster energy\b/i, ~r/\bmonster\b/i], 34, "Monster Energy"},
    {[~r/\brockstar\b/i], 33, "Rockstar Energy"},
    {[~r/\b5[- ]?hour energy\b/i], 350, "5-hour Energy (shot)"},
    {[~r/\benergy drink\b/i], 32, "energy drink (generic)"},

    # Soda
    {[~r/\bdiet coke\b/i, ~r/\bcoke zero\b/i, ~r/\bcola zero\b/i, ~r/\bdiet cola\b/i], 12,
     "coca-cola zero / diet"},
    {[~r/\bcoca[- ]?cola\b/i, ~r/\bcoke\b/i, ~r/\bcola\b/i], 10, "coca-cola"},
    {[~r/\bpepsi\b/i], 10, "pepsi"}
  ]

  @doc "Return `%{\"caffeine_per_100g\" => mg, \"match_label\" => name}` or nil."
  def lookup_per_100g(food_label) when is_binary(food_label) and food_label != "" do
    Enum.find_value(@rules, fn {patterns, mg, canonical} ->
      if Enum.any?(patterns, &Regex.match?(&1, food_label)),
        do: %{"caffeine_per_100g" => mg, "match_label" => canonical}
    end)
  end

  def lookup_per_100g(_), do: nil
end
